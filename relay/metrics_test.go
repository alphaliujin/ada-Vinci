package main

import "testing"

func TestNetRate(t *testing.T) {
	cases := []struct {
		prev, cur uint64
		seconds   float64
		want      float64
	}{
		{0, 1000, 2, 500},
		{1000, 1000, 1, 0},
		{2000, 1000, 1, 0},
		{0, 1000, 0, 0},
	}
	for _, c := range cases {
		if got := netRate(c.prev, c.cur, c.seconds); got != c.want {
			t.Fatalf("netRate(%d,%d,%v)=%v, want %v", c.prev, c.cur, c.seconds, got, c.want)
		}
	}
}

func TestPercent(t *testing.T) {
	if got := percent(50, 200); got != 25 {
		t.Fatalf("percent(50,200) = %v, want 25", got)
	}
	if got := percent(1, 0); got != 0 {
		t.Fatalf("percent(1,0) = %v, want 0", got)
	}
	if got := percent(300, 200); got != 100 {
		t.Fatalf("percent(300,200) = %v, want clamp 100", got)
	}
}
