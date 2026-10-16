package proto

import (
	"io"
	"testing"
	"time"
)

// TestAbnormalCloseSurfacesError 对端 CLOSE(0x0001) → 读取端收到 CloseError 而非静默 EOF。
func TestAbnormalCloseSurfacesError(t *testing.T) {
	init, _, accepted := newPair(t)
	c, _ := init.OpenChannel([]byte(`{"type":"exec"}`))
	srv := recvChannel(t, accepted)
	c.closeWith(CloseUnknownMachine, false) // 用非 NORMAL 原因关
	_, err := srv.Read(make([]byte, 8))
	ce, ok := err.(*CloseError)
	if !ok || ce.Reason != CloseUnknownMachine {
		t.Fatalf("err=%v, want CloseError{0x0001}", err)
	}
}

// TestLateDataTolerated CLOSE 后迟到的 DATA/WINDOW 必须被忽略而非杀会话。
func TestLateDataTolerated(t *testing.T) {
	ti, ta := PipePair()
	acc := NewSession(ta, RoleAcceptor, HandlerFunc(func(*Channel, []byte) error { return nil }))
	init := NewSession(ti, RoleInitiator, nil)
	t.Cleanup(func() { init.Close(); acc.Close() })

	_ = rawSend(ti, Frame{Kind: KindOpen, Channel: 1, Payload: []byte(`{}`)})
	time.Sleep(50 * time.Millisecond) // 让接受方注册通道
	_ = rawSend(ti, Frame{Kind: KindClose, Channel: 1, Payload: []byte{0x00, 0x00}})
	_ = rawSend(ti, Frame{Kind: KindData, Channel: 1, Payload: []byte("late")}) // 迟到
	_ = rawSend(ti, Frame{Kind: KindWindow, Channel: 1, Payload: []byte{0, 0, 1, 0}})

	select {
	case <-acc.Done():
		t.Fatalf("会话被迟到帧杀死: %v", acc.Err())
	case <-time.After(200 * time.Millisecond):
	}
}

// TestOpenOnInitiatorKilled OPEN 到达 Initiator 角色会话 → 协议错误终止。
func TestOpenOnInitiatorKilled(t *testing.T) {
	ti, ta := PipePair()
	acc := NewSession(ta, RoleAcceptor, nil)
	init := NewSession(ti, RoleInitiator, nil)
	t.Cleanup(func() { init.Close(); acc.Close() })

	// 从对端（合法 Acceptor）向 Initiator 会话注入 OPEN——只有 Acceptor 才允许收到 OPEN
	_ = rawSend(ta, Frame{Kind: KindOpen, Channel: 1, Payload: []byte(`{}`)})
	select {
	case <-init.Done():
		// 预期：ErrProtocol
	case <-time.After(testTimeout):
		t.Fatal("非法 OPEN 未终止会话")
	}
}

// TestHandlerRejectCloser 接受方 handler 返回错误 → 回 CLOSE(0x0003)，发起方读到 CloseError。
func TestHandlerRejectCloser(t *testing.T) {
	ti, ta := PipePair()
	acc := NewSession(ta, RoleAcceptor, HandlerFunc(func(*Channel, []byte) error {
		return io.ErrUnexpectedEOF // 任意非 nil
	}))
	init := NewSession(ti, RoleInitiator, nil)
	t.Cleanup(func() { init.Close(); acc.Close() })

	c, err := init.OpenChannel([]byte(`{"type":"tcp-forward","dialAddr":"1.2.3.4:5"}`))
	if err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(testTimeout)
	for time.Now().Before(deadline) {
		_, err := c.Read(make([]byte, 8))
		if ce, ok := err.(*CloseError); ok && ce.Reason == CloseRejected {
			return // 通过
		}
		if err != nil && err != io.EOF {
			t.Fatalf("err=%v, want CloseError{0x0003}", err)
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("未收到 REJECTED 关闭")
}

// TestBidirectionalHalfClose 双向独立半关闭，各端各读尽一次。
func TestBidirectionalHalfClose(t *testing.T) {
	init, _, accepted := newPair(t)
	c, _ := init.OpenChannel([]byte(`{"type":"exec"}`))
	srv := recvChannel(t, accepted)

	c.Write([]byte("abc"))
	c.Close()
	got, err := io.ReadAll(srv)
	if err != nil || string(got) != "abc" {
		t.Fatalf("srv got=%q err=%v", got, err)
	}
	srv.Write([]byte("def"))
	srv.Close()
	got2, err := io.ReadAll(c)
	if err != nil || string(got2) != "def" {
		t.Fatalf("cli got=%q err=%v", got2, err)
	}
}
