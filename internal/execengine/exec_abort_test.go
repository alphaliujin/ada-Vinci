//go:build unix

package execengine

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
)

// blockingRW 读侧从 pipe 取请求；写侧一直阻塞到 CloseReason 被调用，模拟
// 对端停读、发送窗口耗尽导致流控 Write 卡死。
type blockingRW struct {
	r            *io.PipeReader
	unblock      chan struct{}
	writeStarted chan struct{}
	closeBlocked <-chan struct{}
	once         sync.Once
	reason       atomic.Uint32
}

var errRWClosed = errors.New("测试 rw：CloseReason 后写入失败")

func (b *blockingRW) Read(p []byte) (int, error) { return b.r.Read(p) }

func (b *blockingRW) Write(p []byte) (int, error) {
	select {
	case b.writeStarted <- struct{}{}:
	default:
	}
	<-b.unblock
	return 0, errRWClosed
}

func (b *blockingRW) CloseReason(reason uint16) error {
	b.reason.Store(uint32(reason))
	if b.closeBlocked != nil {
		<-b.closeBlocked
	}
	b.once.Do(func() { close(b.unblock) })
	return nil
}

// gatedRW 写侧在 gate 释放前阻塞，并记录写出的行：模拟对端暂时停读
// （链路仍活着，只是暂无读取）。用于验证单个停滞的直答不会拆掉会话。
type gatedRW struct {
	r     *io.PipeReader
	gate  chan struct{}
	mu    sync.Mutex
	lines []string
}

func (g *gatedRW) Read(p []byte) (int, error) { return g.r.Read(p) }

func (g *gatedRW) Write(p []byte) (int, error) {
	<-g.gate
	g.mu.Lock()
	g.lines = append(g.lines, strings.TrimSpace(string(p)))
	g.mu.Unlock()
	return len(p), nil
}

func (g *gatedRW) CloseReason(uint16) error { return nil }

func (g *gatedRW) saw(sub string) bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	for _, line := range g.lines {
		if strings.Contains(line, sub) {
			return true
		}
	}
	return false
}

// 对端暂时停读时，直答响应只能排队等待：单个请求的停滞不构成致命故障，
// 读循环必须继续可读（取消通知仍能处理），写端恢复后响应照常送达。
// 修复前定时器 5s 到期就关闭会话，正常的一阵卡顿会被判死。
func TestSingleStalledDirectReplyDoesNotEndSession(t *testing.T) {
	pr, pw := io.Pipe()
	rw := &gatedRW{r: pr, gate: make(chan struct{})}
	var releaseOnce sync.Once
	release := func() { releaseOnce.Do(func() { close(rw.gate) }) }
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		done <- Serve(ctx, rw, DefaultOptions())
		close(done)
	}()
	t.Cleanup(func() {
		release()
		cancel()
		pw.Close()
		pr.Close()
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			t.Error("Serve 清理未完成")
		}
	})

	// 两条 ping 一次写入：旧实现在第一条上卡满 5s 就返回，不会回来读第二条，
	// 分两次写会让测试自身阻塞在管道写入上，无法给出明确的断言失败。
	if _, err := pw.Write([]byte("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\n" +
		"{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ping\"}\n")); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-done:
		t.Fatalf("单个停滞的直答不应结束会话: %v", err)
	case <-time.After(7 * time.Second):
	}

	release()
	deadline := time.Now().Add(5 * time.Second)
	for !(rw.saw(`"id":2`) && rw.saw(`"id":3`)) {
		if time.Now().After(deadline) {
			t.Fatal("写端恢复后排队中的应答应送达")
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// 直答积压到上限说明写端长期停滞：此时必须终止，不能无限占用读循环。
func TestDirectReplyBacklogTerminatesSession(t *testing.T) {
	for _, method := range []string{"backlog", "blocked-close"} {
		t.Run(method, func(t *testing.T) {
			pr, pw := io.Pipe()
			rw := &blockingRW{r: pr, unblock: make(chan struct{}), writeStarted: make(chan struct{}, 1)}
			closeGate := make(chan struct{})
			if method == "blocked-close" {
				rw.closeBlocked = closeGate
			}
			ctx, cancel := context.WithCancel(context.Background())
			done := make(chan error, 1)
			go func() {
				done <- Serve(ctx, rw, DefaultOptions())
				close(done)
			}()
			gateClosed := false
			t.Cleanup(func() {
				if !gateClosed {
					close(closeGate)
				}
				cancel()
				rw.CloseReason(proto.CloseProtocol)
				pw.Close()
				pr.Close()
				select {
				case <-done:
				case <-time.After(5 * time.Second):
					t.Error("Serve 清理未完成")
				}
			})

			var batch []byte
			// 容量之外多送两条：writer 先取走一条，剩下的必须填满队列后才能触发上限。
			for id := 2; id <= 2+maxPendingDirectReplies+1; id++ {
				ping := mustJSON(map[string]any{"jsonrpc": "2.0", "id": id, "method": "ping"})
				batch = append(batch, append(ping, '\n')...)
			}
			if _, err := pw.Write(batch); err != nil {
				t.Fatal(err)
			}
			select {
			case err := <-done:
				if !errors.Is(err, context.DeadlineExceeded) {
					t.Fatalf("直答积压应结束会话: %v", err)
				}
				if method == "blocked-close" {
					close(closeGate)
					gateClosed = true
				}
				// abort 在独立 goroutine 中执行：等它把原因码写进来再断言。
				deadline := time.Now().Add(3 * time.Second)
				for uint16(rw.reason.Load()) != proto.CloseProtocol {
					if time.Now().After(deadline) {
						t.Fatalf("响应未能完整送达，应以 PROTOCOL 关闭: 0x%04x", uint16(rw.reason.Load()))
					}
					time.Sleep(5 * time.Millisecond)
				}
			case <-time.After(7 * time.Second):
				t.Fatal("直答积压到上限后仍未结束会话")
			}
		})
	}
}

// TestExecAbortClosesProtocol 回归：进程退出后输出排空停滞时，abort 必须以
// PROTOCOL 关闭通道——用 NORMAL 会把「结果可能已截断」伪装成正常结束。
// 同时验证 abort 是异步的：Write 阻塞到 CloseReason 才返回，同步 abort 会
// 卡住串行 worker。
func TestExecAbortClosesProtocol(t *testing.T) {
	pr, pw := io.Pipe()
	defer pr.Close()
	defer pw.Close()
	rw := &blockingRW{r: pr, unblock: make(chan struct{})}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go Serve(ctx, rw, DefaultOptions())

	req, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0", "id": 1, "method": "tools/call",
		"params": map[string]any{
			"name": "exec", "arguments": map[string]any{"command": "sh -c 'printf hi'"},
		},
	})
	if _, err := pw.Write(append(req, '\n')); err != nil {
		t.Fatal(err)
	}

	// 排空停滞需走满一个 grace 才关读端、再一个 grace 才 abort；留足余量。
	select {
	case <-rw.unblock:
		if got := uint16(rw.reason.Load()); got != proto.CloseProtocol {
			t.Fatalf("abort 应以 PROTOCOL(0x%04x) 关闭，收到 0x%04x", proto.CloseProtocol, got)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("排空停滞时 abort 未在限时内触发")
	}
}

// 对端只发请求、不读响应时，响应写会卡在流控；Serve 收尾必须有界等待并
// 异步 abort，否则 worker/通道/响应缓冲永久泄漏（通道路径的 DoS 回归）。
func TestServeAbortsStalledResponse(t *testing.T) {
	pr, pw := io.Pipe()
	rw := &blockingRW{r: pr, unblock: make(chan struct{}), writeStarted: make(chan struct{}, 1)}
	opts := DefaultOptions()
	opts.Collector = &fakeCollector{}
	opts.ResponseDrainTimeout = 50 * time.Millisecond
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		done <- Serve(ctx, rw, opts)
		close(done)
	}()
	t.Cleanup(func() {
		cancel()
		rw.CloseReason(proto.CloseProtocol)
		pw.Close()
		pr.Close()
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			t.Error("Serve 清理未完成")
		}
	})

	req, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0", "id": 1, "method": "tools/call",
		"params": map[string]any{"name": "system_info", "arguments": map[string]any{}},
	})
	if _, err := pw.Write(append(req, '\n')); err != nil {
		t.Fatal(err)
	}
	// 等 worker 真正开始写响应（此时 serveCtx 尚未取消），再关闭读端触发收尾；
	// 否则 worker 可能先看到取消而跳过派发，测试就碰不到响应写路径。
	select {
	case <-rw.writeStarted:
	case <-time.After(2 * time.Second):
		t.Fatal("worker 未开始写响应")
	}
	// 关闭读端触发 Serve 收尾；worker 已阻塞在响应 Write 上。
	pw.Close()

	select {
	case <-done:
	case <-time.After(3 * time.Second):
		t.Fatal("响应写停滞时 Serve 未在 ResponseDrainTimeout 后收尾")
	}
	select {
	case <-rw.unblock:
	case <-time.After(time.Second):
		t.Fatal("响应写停滞时未触发 abort/CloseReason")
	}
	if got := uint16(rw.reason.Load()); got != proto.CloseProtocol {
		t.Fatalf("响应写停滞应以 PROTOCOL 关闭通道，收到 0x%04x", got)
	}
}
