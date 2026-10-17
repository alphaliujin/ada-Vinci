package agent

import (
	"math/rand"
	"testing"
	"time"
)

func TestBackoffSequence(t *testing.T) {
	b := NewBackoff(time.Second, 60*time.Second, 0, nil)
	want := []time.Duration{1, 2, 4, 8, 16, 32, 60, 60}
	for i, w := range want {
		if got := b.Next(); got != w*time.Second {
			t.Fatalf("第 %d 次: got %v want %v", i+1, got, w*time.Second)
		}
	}
	b.Reset()
	if got := b.Next(); got != time.Second {
		t.Fatalf("Reset 后应回 1s，got %v", got)
	}
}

func TestBackoffJitterBounded(t *testing.T) {
	b := NewBackoff(time.Second, 60*time.Second, 0.2, rand.New(rand.NewSource(42)))
	for i := 0; i < 50; i++ {
		got := b.Next()
		// 档位先取整再叠加 ±20%，档位单调递增，用宽松界验证夹逼
		if got < 800*time.Millisecond {
			t.Fatalf("低于下界: %v", got)
		}
		b.Reset() // 固定 1s 档位反复采样
		if got > 1200*time.Millisecond {
			t.Fatalf("高于上界: %v", got)
		}
	}
}
