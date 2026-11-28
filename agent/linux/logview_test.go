package main

import (
	"strings"
	"testing"

	"github.com/alpha/ada-vinci/internal/agent"
	"github.com/mattn/go-runewidth"
)

// logsWithText 构造一组纯文本日志条目（视口只关心顺序与文本）。
func logsWithText(list ...string) []agent.LogEntry {
	entries := make([]agent.LogEntry, len(list))
	for i, s := range list {
		entries[i] = agent.LogEntry{Text: s}
	}
	return entries
}

// texts 提取日志条目文本，便于按顺序断言。
func texts(entries []agent.LogEntry) []string {
	out := make([]string, len(entries))
	for i, e := range entries {
		out[i] = e.Text
	}
	return out
}

func TestLogViewFollowsNewEntries(t *testing.T) {
	v := newLogView(100)
	v.setSize(80, 3)
	v.append(logsWithText("a", "b", "c", "d"))
	got := texts(v.visible())
	if strings.Join(got, ",") != "b,c,d" {
		t.Fatalf("got %v", got)
	}
	v.append(logsWithText("e"))
	if got := texts(v.visible()); got[len(got)-1] != "e" {
		t.Fatalf("跟随失败: %v", got)
	}
}

func TestLogViewPauseOnScrollUpAndResume(t *testing.T) {
	v := newLogView(100)
	v.setSize(80, 2)
	v.append(logsWithText("a", "b", "c", "d", "e"))
	v.scrollUp(2)
	if v.newCount() != 2 {
		t.Fatalf("newCount=%d", v.newCount())
	}
	v.append(logsWithText("f"))
	if got := texts(v.visible()); got[0] != "b" || got[1] != "c" {
		t.Fatalf("暂停后视口被移动: %v", got)
	}
	v.toBottom()
	if v.newCount() != 0 {
		t.Fatal("回底后应恢复跟随")
	}
}

func TestLogViewScrollUpClampsAtTop(t *testing.T) {
	v := newLogView(100)
	v.setSize(80, 2)
	v.append(logsWithText("a", "b", "c", "d", "e"))
	v.scrollUp(99)
	if got := texts(v.visible()); strings.Join(got, ",") != "a,b" {
		t.Fatalf("应停在顶部: %v", got)
	}
	if v.newCount() != 3 {
		t.Fatalf("newCount=%d", v.newCount())
	}
	if v.follow {
		t.Fatal("上滚后应暂停跟随")
	}
}

func TestLogViewScrollDownResumesFollow(t *testing.T) {
	v := newLogView(100)
	v.setSize(80, 2)
	v.append(logsWithText("a", "b", "c", "d", "e"))
	v.scrollUp(2)
	v.scrollDown(1)
	if v.newCount() != 1 {
		t.Fatalf("newCount=%d", v.newCount())
	}
	if v.follow {
		t.Fatal("尚未回底时不应跟随")
	}
	v.scrollDown(1)
	if v.newCount() != 0 || !v.follow {
		t.Fatalf("回底后应恢复跟随: newCount=%d follow=%v", v.newCount(), v.follow)
	}
}

func TestLogViewToggleFollow(t *testing.T) {
	v := newLogView(100)
	v.setSize(80, 1)
	v.append(logsWithText("a", "b"))
	v.toggleFollow()
	if v.follow {
		t.Fatal("切换后应暂停跟随")
	}
	v.append(logsWithText("c"))
	if got := texts(v.visible()); len(got) != 1 || got[0] != "b" {
		t.Fatalf("暂停后视口不应被新日志拉动: %v", got)
	}
	v.toggleFollow()
	if !v.follow || v.newCount() != 0 {
		t.Fatalf("再次切换应回到底部跟随: newCount=%d follow=%v", v.newCount(), v.follow)
	}
	if got := texts(v.visible()); got[0] != "c" {
		t.Fatalf("恢复跟随后应显示最新日志: %v", got)
	}
}

func TestLogViewCapacityDropsOldest(t *testing.T) {
	v := newLogView(3)
	v.setSize(80, 2)
	v.append(logsWithText("a", "b", "c", "d", "e"))
	if got := texts(v.visible()); strings.Join(got, ",") != "d,e" {
		t.Fatalf("跟随模式应显示最新条目: %v", got)
	}
}

func TestLogViewCapacityKeepsPausedContent(t *testing.T) {
	v := newLogView(5)
	v.setSize(80, 2)
	v.append(logsWithText("a", "b", "c", "d", "e"))
	v.scrollUp(1) // 视口 c,d，下方 1 条（e）
	v.append(logsWithText("f", "g"))
	// 丢弃 a,b 后 c,d 仍应留在视口原位，新日志不得把视口拉向底部。
	if got := texts(v.visible()); strings.Join(got, ",") != "c,d" {
		t.Fatalf("暂停时容量裁剪移动了视口: %v", got)
	}
}

func TestLogViewCapacityAtTopKeepsTop(t *testing.T) {
	v := newLogView(5)
	v.setSize(80, 2)
	v.append(logsWithText("a", "b", "c", "d", "e"))
	v.toTop() // 视口 a,b，offset 到达上限
	v.append(logsWithText("f", "g"))
	// a,b 被丢弃后应贴住新的顶部 c,d。
	if got := texts(v.visible()); strings.Join(got, ",") != "c,d" {
		t.Fatalf("顶部暂停时丢弃最旧后应仍贴顶: %v", got)
	}
	if v.newCount() != 3 {
		t.Fatalf("newCount=%d", v.newCount())
	}
	if v.follow {
		t.Fatal("顶部不应恢复跟随")
	}
}

func TestTruncateToWidth(t *testing.T) {
	if got := truncateToWidth("abcdef", 6); got != "abcdef" {
		t.Fatalf("未超宽不应截断: %q", got)
	}
	if got := truncateToWidth("abcdef", 0); got != "" {
		t.Fatalf("宽度 0 应返回空串: %q", got)
	}
	// 省略号宽度随 locale 变化（CJK 环境占 2 列），期望值按实际宽度推导。
	ellipsisWidth := runewidth.RuneWidth('…')
	cut := func(s string, width int) string {
		limit := width - ellipsisWidth
		var b strings.Builder
		used := 0
		for _, r := range s {
			rw := runewidth.RuneWidth(r)
			if used+rw > limit {
				break
			}
			b.WriteRune(r)
			used += rw
		}
		return b.String() + "…"
	}
	got := truncateToWidth("中文abc", 5)
	if want := cut("中文abc", 5); got != want {
		t.Fatalf("got %q want %q", got, want)
	}
	if runewidth.StringWidth(got) > 5 {
		t.Fatalf("显示宽度超限: %q width=%d", got, runewidth.StringWidth(got))
	}
	if got, want := truncateToWidth("hello", 4), cut("hello", 4); got != want {
		t.Fatalf("got %q want %q", got, want)
	}
	if ellipsisWidth > 1 {
		// 省略号比目标还宽时应返回空串，而不是超宽输出。
		if got := truncateToWidth("abc", 1); got != "" {
			t.Fatalf("省略号放不下时应返回空串: %q", got)
		}
	}
}
