package proto

import (
	"bytes"
	"sync"
	"testing"
	"time"
)

func TestPingPong(t *testing.T) {
	init, acc, _ := newPair(t)
	if err := init.Ping(2 * time.Second); err != nil {
		t.Fatalf("Ping: %v", err)
	}
	if err := acc.Ping(2 * time.Second); err != nil {
		t.Fatalf("反向 Ping: %v", err)
	}
}

// TestPingSatisfiedByIncomingPing §4：收到 PING 与收到 PONG 一样是存活信号。
// 对端只发 PING、不回 PONG 时，本端 Ping 也必须在超时前成功返回。
func TestPingSatisfiedByIncomingPing(t *testing.T) {
	ti, ta := PipePair()
	sess := NewSession(ti, RoleInitiator, nil)
	t.Cleanup(func() { sess.Close(); ta.Close() })

	done := make(chan error, 1)
	go func() { done <- sess.Ping(2 * time.Second) }()
	time.Sleep(20 * time.Millisecond)
	if err := rawSend(ta, Frame{Kind: KindPing, Payload: []byte("peer")}); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("收到 PING 后 Ping 仍失败: %v", err)
		}
	case <-time.After(testTimeout):
		t.Fatal("收到 PING 后 Ping 未返回")
	}
}

// recTransport 记录本端发出的原始帧（测试观察出帧用，不改变传输行为）。
type recTransport struct {
	Transport
	mu   sync.Mutex
	sent [][]byte
}

func (r *recTransport) Send(b []byte) error {
	cp := append([]byte(nil), b...)
	r.mu.Lock()
	r.sent = append(r.sent, cp)
	r.mu.Unlock()
	return r.Transport.Send(b)
}

func (r *recTransport) pong() (Frame, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, b := range r.sent {
		f, err := Decode(b)
		if err == nil && f.Kind == KindPong {
			return f, true
		}
	}
	return Frame{}, false
}

// TestPongEchoesPayload 契约钉子（§6.3）：PONG 必须原样回显 PING 的 payload，
// 防止未来实现改丢回显（Swift 移植对齐依赖此行为）。
func TestPongEchoesPayload(t *testing.T) {
	ti, ta := PipePair()
	rec := &recTransport{Transport: ta}
	acc := NewSession(rec, RoleAcceptor, nil)
	init := NewSession(ti, RoleInitiator, nil)
	t.Cleanup(func() { init.Close(); acc.Close() })

	want := []byte("nonce-1234")
	if err := rawSend(ti, Frame{Kind: KindPing, Payload: want}); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(testTimeout)
	for time.Now().Before(deadline) {
		if f, ok := rec.pong(); ok {
			if f.Channel != 0 || !bytes.Equal(f.Payload, want) {
				t.Fatalf("PONG channel=%d payload=%q, want channel 0 payload %q", f.Channel, f.Payload, want)
			}
			return
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatal("未见 PONG 回显")
}

func TestEventsChannel(t *testing.T) {
	init, acc, _ := newPair(t)
	if err := init.SendEvent([]byte(`{"type":"register","protoVersion":1,"role":"client"}`)); err != nil {
		t.Fatal(err)
	}
	select {
	case ev := <-acc.Events():
		if string(ev) != `{"type":"register","protoVersion":1,"role":"client"}` {
			t.Fatalf("event=%s", ev)
		}
	case <-time.After(testTimeout):
		t.Fatal("事件未到达")
	}
}
