package agent

import (
	"testing"
	"time"
)

func TestFormatBytes(t *testing.T) {
	cases := map[int64]string{0: "0 B", 1023: "1023 B", 1024: "1.0 KiB", 1536: "1.5 KiB", 1572864: "1.5 MiB"}
	for n, want := range cases {
		if got := FormatBytes(n); got != want {
			t.Fatalf("%d: got %q want %q", n, got, want)
		}
	}
}

func TestFormatLogLine(t *testing.T) {
	tm := time.Date(2026, 11, 28, 9, 5, 7, 0, time.Local)
	if got := FormatLogLine(LogEntry{Time: tm, Text: "hi"}); got != "09:05:07  hi" {
		t.Fatalf("got %q", got)
	}
	if got := FormatLogLine(LogEntry{Time: tm, Level: LogWarn, Text: "hi"}); got != "09:05:07  警告  hi" {
		t.Fatalf("got %q", got)
	}
}

func TestFormatAttached(t *testing.T) {
	if FormatAttached(0) != "未接入" || FormatAttached(3) != "已接入（3）" {
		t.Fatal("文案不符")
	}
}
