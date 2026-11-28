package main

import (
	"strings"

	"github.com/mattn/go-runewidth"

	"github.com/alpha/ada-vinci/internal/agent"
)

// logView 轻量日志视口：保留最近 capacity 条日志，只暴露可见窗口。
//
// offset 是视口底部与最新条目之间的条目数（即视口下方的新日志数）：
// offset == 0 表示跟随最新日志；上滚会增加 offset 并暂停跟随，回底时归零。
type logView struct {
	entries  []agent.LogEntry
	capacity int
	width    int
	height   int
	offset   int
	follow   bool
}

// newLogView 创建按容量保留最新日志的视口，默认跟随最新日志。
func newLogView(capacity int) logView {
	if capacity < 1 {
		capacity = 1
	}
	return logView{capacity: capacity, follow: true}
}

// append 追加日志，超出容量时丢弃最旧条目。跟随时保持贴底；
// 暂停时把 offset 增加新条目数，使可见内容不被新日志拉动。
func (v *logView) append(entries []agent.LogEntry) {
	if len(entries) == 0 {
		return
	}
	v.entries = append(v.entries, entries...)
	if overflow := len(v.entries) - v.capacity; overflow > 0 {
		v.entries = append(v.entries[:0], v.entries[overflow:]...)
	}
	if v.follow {
		v.offset = 0
		return
	}
	v.offset += len(entries)
	v.clampOffset()
}

// setSize 记录视口尺寸；高度变化后重新钳制滚动偏移。
func (v *logView) setSize(width, height int) {
	v.width = width
	v.height = height
	v.clampOffset()
}

// visible 返回当前窗口内的日志（从旧到新），至多 height 条。
//
// 返回的切片与内部存储共享底层数组（别名），仅在下次 append（含容量裁剪）
// 之前有效；调用方不得修改返回的切片或其元素。
func (v *logView) visible() []agent.LogEntry {
	if v.height <= 0 || len(v.entries) == 0 {
		return nil
	}
	end := len(v.entries) - v.offset
	if end > len(v.entries) {
		end = len(v.entries)
	}
	if end < 0 {
		end = 0
	}
	start := end - v.height
	if start < 0 {
		start = 0
	}
	return v.entries[start:end]
}

// scrollUp 向上滚动 n 条并暂停跟随；到顶即停。
func (v *logView) scrollUp(n int) {
	if n <= 0 {
		return
	}
	v.follow = false
	v.offset += n
	v.clampOffset()
}

// scrollDown 向下滚动 n 条；回到底部时恢复跟随。
func (v *logView) scrollDown(n int) {
	if n <= 0 {
		return
	}
	v.offset -= n
	if v.offset <= 0 {
		v.offset = 0
		v.follow = true
	}
}

// toTop 跳到最旧一屏并暂停跟随。
func (v *logView) toTop() {
	v.follow = false
	v.offset = len(v.entries) - v.height
	v.clampOffset()
}

// toBottom 回到底部并恢复跟随。
func (v *logView) toBottom() {
	v.offset = 0
	v.follow = true
}

// toggleFollow 切换跟随状态；恢复跟随时回到底部。
func (v *logView) toggleFollow() {
	if v.follow {
		v.follow = false
		return
	}
	v.toBottom()
}

// newCount 返回暂停时视口下方（尚未看到）的新日志数。
func (v *logView) newCount() int { return v.offset }

// clampOffset 保证 offset 落在 [0, len(entries)-height]，避免滚过顶部。
func (v *logView) clampOffset() {
	maxOffset := len(v.entries) - v.height
	if maxOffset < 0 {
		maxOffset = 0
	}
	if v.offset > maxOffset {
		v.offset = maxOffset
	}
	if v.offset < 0 {
		v.offset = 0
	}
}

// truncateToWidth 按终端显示宽度截断单行文本：保留行首，超宽时以 … 结尾。
// width <= 0 返回空串；宽字符（如中文）按 runewidth.RuneWidth 计列宽。
func truncateToWidth(s string, width int) string {
	if width <= 0 {
		return ""
	}
	if runewidth.StringWidth(s) <= width {
		return s
	}
	// 省略号宽度随 locale 变化（CJK 环境下 … 占 2 列），不能硬编码 1 列。
	ellipsisWidth := runewidth.RuneWidth('…')
	if ellipsisWidth > width {
		return "" // 目标宽度连省略号都放不下。
	}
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
