package proto

import (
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
