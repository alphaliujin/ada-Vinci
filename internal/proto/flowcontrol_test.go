package proto

import (
	"bytes"
	"crypto/rand"
	"errors"
	"io"
	"testing"
	"time"
)

// TestWindowDrivesLargeTransfer 初始信用 256 KiB，写 1 MiB 必须依赖 WINDOW 往返。
func TestWindowDrivesLargeTransfer(t *testing.T) {
	init, _, accepted := newPair(t)
	c, _ := init.OpenChannel([]byte(`{"type":"exec"}`))
	srv := recvChannel(t, accepted)

	payload := make([]byte, 1<<20)
	rand.Read(payload)
	go func() {
		if _, err := c.Write(payload); err != nil {
			t.Errorf("Write: %v", err)
		}
		c.Close()
	}()
	got := readN(t, srv, len(payload))
	if !bytes.Equal(got, payload) {
		t.Fatalf("1 MiB 传输不一致：len=%d", len(got))
	}
	if _, err := srv.Read(make([]byte, 1)); err != io.EOF {
		t.Fatalf("want EOF after close, got %v", err)
	}
}

// TestWriteBlocksWhenCreditExhausted 对端不读 → 写满 256 KiB 后必须阻塞而非记账超发。
func TestWriteBlocksWhenCreditExhausted(t *testing.T) {
	init, _, accepted := newPair(t)
	c, _ := init.OpenChannel([]byte(`{"type":"exec"}`))
	srv := recvChannel(t, accepted)
	_ = srv // 故意不读

	done := make(chan int, 1)
	go func() {
		n, _ := c.Write(make([]byte, (256<<10)+(64<<10))) // 超出初始信用 64 KiB
		done <- n
	}()
	select {
	case n := <-done:
		t.Fatalf("写未阻塞，完成 %d 字节（应停在 256 KiB）", n)
	case <-time.After(300 * time.Millisecond):
	}
	// 开始读 → WINDOW 归还 → 写解除阻塞
	got := readN(t, srv, (256<<10)+(64<<10))
	if len(got) != (256<<10)+(64<<10) {
		t.Fatalf("读得 %d", len(got))
	}
}

// TestOverspendKillsSession 对端绕过协议直发超预算 DATA → 会话以 ErrFlowControl 终止。
func TestOverspendKillsSession(t *testing.T) {
	ti, ta := PipePair()
	acc := NewSession(ta, RoleAcceptor, HandlerFunc(func(*Channel, []byte) error { return nil }))
	init := NewSession(ti, RoleInitiator, nil)
	t.Cleanup(func() { init.Close(); acc.Close() })

	// 手工直发满载荷 DATA 至远超 256 KiB 预算（17 × 32 KiB = 544 KiB），不经信用控制
	f := Frame{Kind: KindOpen, Channel: 1, Payload: []byte(`{}`)}
	if err := rawSend(ti, f); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 17; i++ { // 17 × 32 KiB = 544 KiB
		if err := rawSend(ti, Frame{Kind: KindData, Channel: 1, Payload: make([]byte, MaxPayload)}); err != nil {
			// 对端已按超收杀会话并关闭管道（PipePair 共享 done）——
			// 这正是被测行为发生的信号，跳出循环去验收 Done/Err。
			break
		}
	}
	select {
	case <-acc.Done():
		if !errors.Is(acc.Err(), ErrFlowControl) {
			t.Fatalf("want ErrFlowControl, got %v", acc.Err())
		}
	case <-time.After(testTimeout):
		t.Fatal("超收未杀会话")
	}
}

// rawSend 绕过 Session 直接送一帧（测试注入用）。
func rawSend(t Transport, f Frame) error { return t.Send(f.Encode()) }
