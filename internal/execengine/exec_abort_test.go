//go:build unix

package execengine

import (
	"context"
	"encoding/json"
	"errors"
	"io"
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

func TestDirectReplyBackpressureTerminatesSession(t *testing.T) {
	for _, method := range []string{"ping", "overload", "blocked-close"} {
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
			request := mustJSON(map[string]any{"jsonrpc": "2.0", "id": 1, "method": "tools/call",
				"params": map[string]any{"name": "exec", "arguments": map[string]any{
					"command": "sleep 30 & printf ready; wait",
				}}})
			if _, err := pw.Write(append(request, '\n')); err != nil {
				t.Fatal(err)
			}
			select {
			case <-rw.writeStarted:
			case <-time.After(3 * time.Second):
				t.Fatal("命令未开始输出")
			}
			var batch []byte
			if method == "ping" {
				batch = []byte("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\n")
			} else {
				path := t.TempDir()
				for id := 2; id <= 66; id++ {
					request := mustJSON(map[string]any{"jsonrpc": "2.0", "id": id, "method": "tools/call",
						"params": map[string]any{"name": "file_stat", "arguments": map[string]any{"path": path}}})
					batch = append(batch, append(request, '\n')...)
				}
			}
			batch = append(batch, []byte("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1}}\n")...)
			if _, err := pw.Write(batch); err != nil {
				t.Fatal(err)
			}
			select {
			case err := <-done:
				if !errors.Is(err, context.DeadlineExceeded) {
					t.Fatalf("背压超时应结束会话: %v", err)
				}
				if got := uint16(rw.reason.Load()); got != proto.CloseProtocol {
					t.Fatalf("响应未能完整送达，应以 PROTOCOL 关闭: 0x%04x", got)
				}
				if method == "blocked-close" {
					close(closeGate)
					gateClosed = true
				}
			case <-time.After(7 * time.Second):
				t.Fatal("直答响应被 stdout 写锁阻塞，取消通知无法被读取")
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
