package agent

import (
	"testing"
	"time"
)

func TestStateString(t *testing.T) {
	cases := map[RelayState]string{
		StateConnecting: "连接中", StateConnected: "已连接",
		StateReconnecting: "重连中", StateStopped: "已停止",
	}
	for s, w := range cases {
		if s.String() != w {
			t.Fatalf("%d.String()=%q want %q", s, s.String(), w)
		}
	}
}

func TestLogQueueOrderAndDrain(t *testing.T) {
	q := NewLogQueue(3)
	q.Push("a")
	q.Push("b")
	q.Push("c")
	got := q.DrainAll()
	if len(got) != 3 || got[0] != "a" || got[2] != "c" {
		t.Fatalf("got %v", got)
	}
	if again := q.DrainAll(); len(again) != 0 {
		t.Fatalf("排空后应无残留，got %v", again)
	}
}

func TestLogQueueDropsOldest(t *testing.T) {
	q := NewLogQueue(2)
	q.Push("a")
	q.Push("b")
	q.Push("c") // 溢出，丢 a
	got := q.DrainAll()
	if len(got) != 2 || got[0] != "b" || got[1] != "c" {
		t.Fatalf("应丢最旧，got %v", got)
	}
}

func TestStatusRetryIn(t *testing.T) {
	s := Status{State: StateReconnecting, RetryIn: 3 * time.Second, AttachedCount: 2}
	if s.AttachedCount != 2 || s.RetryIn != 3*time.Second {
		t.Fatalf("s=%+v", s)
	}
}
