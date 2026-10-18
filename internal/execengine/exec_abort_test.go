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
	r       *io.PipeReader
	unblock chan struct{}
	once    sync.Once
	reason  atomic.Uint32
}

var errRWClosed = errors.New("测试 rw：CloseReason 后写入失败")

func (b *blockingRW) Read(p []byte) (int, error) { return b.r.Read(p) }

func (b *blockingRW) Write(p []byte) (int, error) {
	<-b.unblock
	return 0, errRWClosed
}

func (b *blockingRW) CloseReason(reason uint16) error {
	b.reason.Store(uint32(reason))
	b.once.Do(func() { close(b.unblock) })
	return nil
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
