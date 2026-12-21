package agent

import (
	"strings"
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
	if len(got) != 3 || got[0].Text != "a" || got[2].Text != "c" {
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
	if len(got) != 2 || got[0].Text != "b" || got[1].Text != "c" {
		t.Fatalf("应丢最旧，got %v", got)
	}
}

// UI 每 250ms 空轮询 DrainAll：空队列必须零分配。
func TestLogQueueEmptyDrainNoAlloc(t *testing.T) {
	q := NewLogQueue(1000)
	if allocs := testing.AllocsPerRun(200, func() { q.DrainAll() }); allocs != 0 {
		t.Fatalf("空 DrainAll 分配了 %v 次，应为 0", allocs)
	}
}

// DrainAll 返回的切片归调用方所有：后续 Push/Drain 不得改动它。
func TestLogQueueDrainOwnership(t *testing.T) {
	q := NewLogQueue(4)
	q.Push("a")
	q.Push("b")
	first := q.DrainAll()
	q.Push("c")
	q.Push("d")
	second := q.DrainAll()
	if len(first) != 2 || first[0].Text != "a" || first[1].Text != "b" {
		t.Fatalf("第一次 drain 结果被改动: %v", first)
	}
	if len(second) != 2 || second[0].Text != "c" || second[1].Text != "d" {
		t.Fatalf("第二次 drain 应得 [c d]，got %v", second)
	}
}

// PushLevel 入队时刻戳记：时间落在调用前后区间内，级别原样保留。
func TestLogQueueStampsTimeAndLevel(t *testing.T) {
	q := NewLogQueue(4)
	before := time.Now()
	q.PushLevel(LogWarn, "w")
	got := q.DrainAll()
	if len(got) != 1 || got[0].Level != LogWarn || got[0].Text != "w" {
		t.Fatalf("got %+v", got)
	}
	if got[0].Time.Before(before) || got[0].Time.After(time.Now()) {
		t.Fatalf("时间戳不在入队区间: %v", got[0].Time)
	}
}

func TestStatusRetryIn(t *testing.T) {
	s := Status{State: StateReconnecting, RetryIn: 3 * time.Second, AttachedCount: 2}
	if s.AttachedCount != 2 || s.RetryIn != 3*time.Second {
		t.Fatalf("s=%+v", s)
	}
}

func TestLogQueueSanitizesControlCharacters(t *testing.T) {
	q := NewLogQueue(4)
	q.PushLevel(LogError, "dial failed: host\n2026-01-01 INFO injected\r\x1b[31m")
	got := q.DrainAll()
	if len(got) != 1 || strings.ContainsAny(got[0].Text, "\n\r\x1b") {
		t.Fatalf("日志应清理换行/控制字符: %q", got[0].Text)
	}
	if !strings.Contains(got[0].Text, "dial failed") {
		t.Fatalf("正常文本应保留: %q", got[0].Text)
	}
}
