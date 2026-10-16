package proto

import (
	"errors"
	"io"
	"testing"
	"time"
)

const testTimeout = 5 * time.Second

// newPair 建立互通的发起方/接受方 Session。acceptor 收到的通道送入 ch（缓冲 16）。
func newPair(t *testing.T) (initiator *Session, acceptor *Session, accepted <-chan *Channel) {
	t.Helper()
	ti, ta := PipePair()
	ch := make(chan *Channel, 16)
	acc := NewSession(ta, RoleAcceptor, HandlerFunc(func(c *Channel, open []byte) error {
		if string(open) != `{"type":"exec"}` {
			t.Errorf("open payload = %q", open)
		}
		ch <- c
		return nil
	}))
	init := NewSession(ti, RoleInitiator, nil)
	t.Cleanup(func() { init.Close(); acc.Close() })
	return init, acc, ch
}

func recvChannel(t *testing.T, ch <-chan *Channel) *Channel {
	t.Helper()
	select {
	case c := <-ch:
		return c
	case <-time.After(testTimeout):
		t.Fatal("等待通道超时")
		return nil
	}
}

// readN 在 testTimeout 内从通道阻塞读满 n 字节（goroutine 包装，防挂起）。
func readN(t *testing.T, ch *Channel, n int) []byte {
	t.Helper()
	type res struct {
		buf []byte
		err error
	}
	done := make(chan res, 1)
	go func() {
		out := make([]byte, 0, n)
		p := make([]byte, 64<<10)
		for len(out) < n {
			m, err := ch.Read(p)
			out = append(out, p[:m]...)
			if err != nil {
				done <- res{out, err}
				return
			}
		}
		done <- res{out, nil}
	}()
	select {
	case r := <-done:
		if r.err != nil {
			t.Fatalf("readN: %v", r.err)
		}
		return r.buf
	case <-time.After(testTimeout):
		t.Fatal("readN 超时")
		return nil
	}
}

func TestOpenAndEcho(t *testing.T) {
	init, _, accepted := newPair(t)
	c, err := init.OpenChannel([]byte(`{"type":"exec"}`))
	if err != nil {
		t.Fatal(err)
	}
	if c.ID() != 1 {
		t.Fatalf("首通道 ID = %d, want 1", c.ID())
	}
	srv := recvChannel(t, accepted)
	if srv.ID() != 1 {
		t.Fatalf("接受方看到 ID = %d, want 1", srv.ID())
	}

	// 双向小数据
	if _, err := c.Write([]byte("ping")); err != nil {
		t.Fatal(err)
	}
	if got := readN(t, srv, 4); string(got) != "ping" {
		t.Fatalf("got %q", got)
	}
	if _, err := srv.Write([]byte("pong")); err != nil {
		t.Fatal(err)
	}
	if got := readN(t, c, 4); string(got) != "pong" {
		t.Fatalf("got %q", got)
	}
}

func TestChannelCloseEOF(t *testing.T) {
	init, _, accepted := newPair(t)
	c, _ := init.OpenChannel([]byte(`{"type":"exec"}`))
	srv := recvChannel(t, accepted)
	c.Write([]byte("tail"))
	c.Close() // 半关闭
	// 接受方读尽后必须得到 EOF
	got, err := io.ReadAll(srv)
	if err != nil || string(got) != "tail" {
		t.Fatalf("got=%q err=%v", got, err)
	}
}

// TestSendFrameRejectsOversizedPayload §3 发送方义务：超过 MaxPayload 的载荷必须在
// sendFrame 层被拒（ErrTooLarge），不得发出违约帧——超限帧上线只会触发对端 Decode 杀会话。
func TestSendFrameRejectsOversizedPayload(t *testing.T) {
	t.Run("SendEvent", func(t *testing.T) {
		init, acc, _ := newPair(t)
		if err := init.SendEvent(make([]byte, MaxPayload+1)); !errors.Is(err, ErrTooLarge) {
			t.Fatalf("SendEvent err=%v, want ErrTooLarge", err)
		}
		// 超限帧不得上线：紧随的合法事件必须是 acceptor 看到的第一条
		if err := init.SendEvent([]byte(`{"type":"x"}`)); err != nil {
			t.Fatal(err)
		}
		select {
		case ev := <-acc.Events():
			if string(ev) != `{"type":"x"}` {
				t.Fatalf("首条事件 = %s", ev)
			}
		case <-time.After(testTimeout):
			t.Fatal("合法事件未到达（超限帧可能已污染管道并杀死对端）")
		}
	})
	t.Run("OpenChannel", func(t *testing.T) {
		init, _, accepted := newPair(t)
		if _, err := init.OpenChannel(make([]byte, MaxPayload+1)); !errors.Is(err, ErrTooLarge) {
			t.Fatalf("OpenChannel err=%v, want ErrTooLarge", err)
		}
		// 对端必须仍活着且能收到后续合法 OPEN（若超限 OPEN 曾上线，acc 已被 Decode 杀死）
		if _, err := init.OpenChannel([]byte(`{"type":"exec"}`)); err != nil {
			t.Fatal(err)
		}
		recvChannel(t, accepted)
	})
}

// TestReceiverIgnoresFlags 契约钉子（§3）：flags 为保留位，接收端忽略其值——
// 手工注入 flags≠0 的合法帧，会话不杀、数据正常投递。
func TestReceiverIgnoresFlags(t *testing.T) {
	init, acc, accepted := newPair(t)
	if err := rawSend(init.t, Frame{Kind: KindOpen, Channel: 1, Payload: []byte(`{"type":"exec"}`)}); err != nil {
		t.Fatal(err)
	}
	data := Frame{Kind: KindData, Channel: 1, Payload: []byte("hi")}.Encode()
	data[1] = 0x7F // Encode 恒置 0，手工改字节注入非零 flags
	if err := init.t.Send(data); err != nil {
		t.Fatal(err)
	}
	srv := recvChannel(t, accepted)
	if got := readN(t, srv, 2); string(got) != "hi" {
		t.Fatalf("got %q", got)
	}
	select {
	case <-acc.Done():
		t.Fatalf("flags≠0 不应杀死会话: %v", acc.Err())
	case <-time.After(200 * time.Millisecond):
	}
}

func TestCloseUnblocksBlockedWriter(t *testing.T) {
	// 回归：closeWith 若缺 Broadcast，信用耗尽的写者会永久挂起。
	init, _, _ := newPair(t)
	c, err := init.OpenChannel([]byte(`{"type":"exec"}`))
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() {
		_, err := c.Write(make([]byte, InitialWindow+1))
		done <- err
	}()
	// 等待写者耗尽信用进入阻塞（轮询确定性同步，避免任意 sleep）
	deadline := time.Now().Add(testTimeout)
	for {
		c.mu.Lock()
		blocked := c.sendCred <= 0
		c.mu.Unlock()
		if blocked || time.Now().After(deadline) {
			break
		}
		time.Sleep(time.Millisecond)
	}
	if err := c.Close(); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-done:
		if err != io.ErrClosedPipe {
			t.Fatalf("want io.ErrClosedPipe, got %v", err)
		}
	case <-time.After(testTimeout):
		t.Fatal("写者未被 Close 唤醒（closeWith 缺 Broadcast）")
	}
}
