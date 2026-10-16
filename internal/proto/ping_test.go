package proto

import (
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
