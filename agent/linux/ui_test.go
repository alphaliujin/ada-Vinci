package main

import (
	"regexp"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/mattn/go-runewidth"

	"github.com/alpha/ada-vinci/internal/agent"
)

// keyRune 构造单个可打印字符的按键消息。
func keyRune(r rune) tea.KeyMsg {
	return tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{r}}
}

// ansiSGR 匹配 ANSI SGR 着色序列，测试宽度断言前先剥离。
var ansiSGR = regexp.MustCompile("\x1b\\[[0-9;]*m")

func stripSGR(s string) string { return ansiSGR.ReplaceAllString(s, "") }

func TestViewModelShowsHeaderStatusAndTraffic(t *testing.T) {
	m := newModel(&agent.Config{Name: "box", SourcePath: "/tmp/agent-linux.json"}, nil, nil, "")
	m.status = agent.Status{State: agent.StateConnected, AttachedCount: 1, BytesIn: 2048, BytesOut: 1024}
	m.width, m.height = 100, 20
	out := m.View()
	for _, want := range []string{"agent-linux " + agent.Version + " — box", "配置: /tmp/agent-linux.json",
		"中转连接: 已连接", "本地接入: 已接入（1）", "↑1.0 KiB", "↓2.0 KiB"} {
		if !strings.Contains(out, want) {
			t.Fatalf("缺少 %q:\n%s", want, out)
		}
	}
}

func TestViewModelShowsLastErrorOnlyWhenSet(t *testing.T) {
	m := newModel(&agent.Config{Name: "box"}, nil, nil, "")
	m.width, m.height = 100, 20
	if strings.Contains(m.View(), "最后错误") {
		t.Fatal("无错误时不应显示")
	}
	m.status.LastError = "连接失败: boom"
	if !strings.Contains(m.View(), "最后错误: 连接失败: boom") {
		t.Fatal("应显示最后错误")
	}
}

func TestModelTickAppendsLogsAndFollows(t *testing.T) {
	a := agent.New(&agent.Config{Name: "box"}, agent.DefaultOptions())
	a.Logs().PushLevel(agent.LogWarn, "警告日志")
	m := newModel(&agent.Config{Name: "box"}, a, nil, "")
	nm, _ := m.Update(tea.WindowSizeMsg{Width: 100, Height: 12})
	m = nm.(model)
	nm, cmd := m.Update(tickMsg(time.Now()))
	m = nm.(model)
	if cmd == nil {
		t.Fatal("tickMsg 应继续调度下一次 tick")
	}
	if !strings.Contains(m.View(), "警告日志") {
		t.Fatalf("tick 后应显示新日志:\n%s", m.View())
	}
	if !m.logs.follow {
		t.Fatal("默认应跟随最新日志")
	}
	if m.status.State != agent.StateConnecting {
		t.Fatalf("状态应来自 agent.Status(): %v", m.status.State)
	}
}

func TestModelTickWhilePausedKeepsViewport(t *testing.T) {
	a := agent.New(&agent.Config{Name: "box"}, agent.DefaultOptions())
	for _, s := range []string{"log0", "log1", "log2", "log3", "log4", "log5"} {
		a.Logs().Push(s)
	}
	m := newModel(&agent.Config{Name: "box"}, a, nil, "")
	nm, _ := m.Update(tea.WindowSizeMsg{Width: 80, Height: 8})
	m = nm.(model)
	nm, _ = m.Update(tickMsg(time.Now()))
	m = nm.(model)

	nm, _ = m.Update(tea.KeyMsg{Type: tea.KeyUp})
	m = nm.(model)
	if m.logs.follow {
		t.Fatal("上滚应暂停跟随")
	}

	a.Logs().Push("log6")
	nm, _ = m.Update(tickMsg(time.Now()))
	m = nm.(model)
	if !strings.Contains(m.View(), "log4") {
		t.Fatalf("暂停后原视口内容应保留:\n%s", m.View())
	}
	if strings.Contains(m.View(), "log6") {
		t.Fatalf("暂停时新日志不应把视口拉到底部:\n%s", m.View())
	}
	if got := m.logs.newCount(); got != 2 {
		t.Fatalf("newCount=%d，期望 2", got)
	}
	if !strings.Contains(m.View(), "已暂停") {
		t.Fatalf("暂停时脚部应提示已暂停:\n%s", m.View())
	}
}

func TestModelFollowToggleKey(t *testing.T) {
	m := newModel(&agent.Config{Name: "box"}, nil, nil, "")
	nm, _ := m.Update(tea.WindowSizeMsg{Width: 80, Height: 10})
	m = nm.(model)
	m.logs.append(logsWithText("a", "b", "c", "d", "e", "f", "g", "h"))

	if !strings.Contains(m.View(), "f 跟随: 开") {
		t.Fatalf("默认脚部应显示跟随开启:\n%s", m.View())
	}
	nm, _ = m.Update(keyRune('f'))
	m = nm.(model)
	if m.logs.follow {
		t.Fatal("f 应切换为暂停")
	}
	if out := m.View(); !strings.Contains(out, "f 跟随: 关") || !strings.Contains(out, "已暂停") {
		t.Fatalf("暂停后脚部不正确:\n%s", out)
	}
	nm, _ = m.Update(keyRune('f'))
	m = nm.(model)
	if !m.logs.follow || m.logs.newCount() != 0 {
		t.Fatalf("再次按 f 应恢复跟随: follow=%v newCount=%d", m.logs.follow, m.logs.newCount())
	}
	if out := m.View(); !strings.Contains(out, "f 跟随: 开") || strings.Contains(out, "已暂停") {
		t.Fatalf("恢复跟随后脚部不正确:\n%s", out)
	}
}

func TestModelHelpToggle(t *testing.T) {
	m := newModel(&agent.Config{Name: "box"}, nil, nil, "")
	m.width, m.height = 100, 20
	if !strings.Contains(m.View(), "? 帮助") {
		t.Fatalf("默认脚部应含帮助提示:\n%s", m.View())
	}
	nm, _ := m.Update(keyRune('?'))
	m = nm.(model)
	out := m.View()
	if !strings.Contains(out, "收起帮助") || !strings.Contains(out, "G 底部") {
		t.Fatalf("展开帮助应显示完整键位:\n%s", out)
	}
	if strings.Contains(out, "f 跟随: 开") {
		t.Fatalf("帮助展开后不应再显示简洁脚部:\n%s", out)
	}
	nm, _ = m.Update(keyRune('?'))
	m = nm.(model)
	if out := m.View(); !strings.Contains(out, "f 跟随: 开") {
		t.Fatalf("再次按 ? 应收起帮助:\n%s", out)
	}
}

// 窄终端下截断会引入 '…'：时间戳前缀必须按 ASCII 语义从原文取，
// 不能对截断后的字符串做字节切片——否则会把 '…' 切开；着色后两段被
// ANSI 序列隔开，终端会看到断裂的多字节字符。
func TestSplitLogPrefixKeepsTimestampRuneSafe(t *testing.T) {
	line := agent.FormatLogLine(agent.LogEntry{
		Time: time.Date(2026, 1, 2, 3, 4, 5, 0, time.UTC), Level: agent.LogInfo, Text: "日志内容"})
	for width := 1; width <= 24; width++ {
		ts, rest := splitLogPrefix(line, width)
		if !utf8.ValidString(ts) || !utf8.ValidString(rest) {
			t.Fatalf("width=%d 切出了非法 UTF-8: ts=%q rest=%q", width, ts, rest)
		}
		if w := runewidth.StringWidth(ts) + runewidth.StringWidth(rest); w > width {
			t.Fatalf("width=%d 两段合计 %d 列: ts=%q rest=%q", width, w, ts, rest)
		}
		if width >= timestampLen+3 {
			if ts != "03:04:05" {
				t.Fatalf("width=%d 时间戳前缀=%q", width, ts)
			}
			if !strings.HasPrefix(rest, "  ") {
				t.Fatalf("width=%d 剩余内容应以两个空格开头: %q", width, rest)
			}
		} else if width == timestampLen {
			if ts != "03:04:05" || rest != "" {
				t.Fatalf("width=%d 应只显示时间戳: ts=%q rest=%q", width, ts, rest)
			}
		}
	}
}

func TestRenderLogLineKeepsValidUTF8AtNarrowWidths(t *testing.T) {
	e := agent.LogEntry{Time: time.Date(2026, 1, 2, 3, 4, 5, 0, time.UTC),
		Level: agent.LogInfo, Text: "日志内容"}
	for width := 1; width <= 12; width++ {
		out := renderLogLine(e, width)
		if !utf8.ValidString(out) {
			t.Fatalf("width=%d 输出了非法 UTF-8: %q", width, out)
		}
		if w := runewidth.StringWidth(stripSGR(out)); w > width {
			t.Fatalf("width=%d 输出宽度 %d 超限: %q", width, w, out)
		}
	}
}

// TestRenderLogLineSanitizesControlChars 远端错误/拨号地址可能带 ESC/BEL；
// 日志渲染必须替换控制字符，不能在终端执行 OSC/CSI 转义。
func TestRenderLogLineSanitizesControlChars(t *testing.T) {
	e := agent.LogEntry{Time: time.Date(2026, 1, 2, 3, 4, 5, 0, time.UTC),
		Level: agent.LogInfo, Text: "x\x1b]52;c;evil\x07y\nz"}
	out := renderLogLine(e, 200)
	visible := stripSGR(out)
	if strings.ContainsAny(visible, "\x1b\x07\n\r") {
		t.Fatalf("渲染结果仍含控制字符: %q", visible)
	}
	if !strings.Contains(visible, "x?]52;c;evil?y?z") {
		t.Fatalf("控制字符未按预期替换: %q", visible)
	}
}

func TestModelWindowSizeUpdatesViewport(t *testing.T) {
	m := newModel(&agent.Config{Name: "box"}, nil, nil, "")
	m.logs.append(logsWithText(
		"log 0", "log 1", "log 2", "log 3", "log 4", "log 5", "log 6", "log 7", "log 8", "log 9",
		"log 10", "log 11", "log 12", "log 13", "log 14", "log 15", "log 16", "log 17", "log 18", "log 19",
	))
	nm, _ := m.Update(tea.WindowSizeMsg{Width: 80, Height: 10})
	m = nm.(model)
	out := m.View()
	if got := len(strings.Split(out, "\n")); got != 10 {
		t.Fatalf("视图应为 10 行，实际 %d:\n%s", got, out)
	}
	if !strings.Contains(out, "log 19") || !strings.Contains(out, "log 15") {
		t.Fatalf("应显示最新一屏:\n%s", out)
	}
	if strings.Contains(out, "log 14") {
		t.Fatalf("视口高度应为 5，不应显示 log 14:\n%s", out)
	}

	// 终端过矮时视口高度钳制为 1，且渲染不 panic。
	nm, _ = m.Update(tea.WindowSizeMsg{Width: 80, Height: 3})
	m = nm.(model)
	if got := m.viewportHeight(); got != 1 {
		t.Fatalf("viewportHeight=%d，期望 1", got)
	}
	if out := m.View(); !strings.Contains(out, "log 19") {
		t.Fatalf("钳制后仍应显示最新一条日志:\n%s", out)
	}
}

// TestModelTickTracksViewportHeightWithLastErrorRow 覆盖「最后错误」行出现/消失时
// tick 必须同步存储的视口高度：否则 g/PgUp/PgDn 会按旧高度钳制，比 View 的
// 渲染高度差一行，顶部最旧日志不可达。
func TestModelTickTracksViewportHeightWithLastErrorRow(t *testing.T) {
	m := newModel(&agent.Config{Name: "box"}, nil, nil, "")
	nm, _ := m.Update(tea.WindowSizeMsg{Width: 80, Height: 10})
	m = nm.(model)
	m.logs.append(logsWithText(
		"log 0", "log 1", "log 2", "log 3", "log 4", "log 5", "log 6", "log 7", "log 8", "log 9",
		"log 10", "log 11", "log 12", "log 13", "log 14", "log 15", "log 16", "log 17", "log 18", "log 19",
	))

	// 错误行出现：固定行 +1，存储高度必须同步收缩。
	m.status.LastError = "连接失败: boom"
	nm, _ = m.Update(tickMsg(time.Now()))
	m = nm.(model)
	if got, want := m.logs.height, m.viewportHeight(); got != want {
		t.Fatalf("错误行出现时存储高度=%d，渲染高度=%d", got, want)
	}
	nm, _ = m.Update(keyRune('g'))
	m = nm.(model)
	if out := m.View(); !strings.Contains(out, "log 0") {
		t.Fatalf("g 到顶后最旧日志应可见:\n%s", out)
	}

	// 错误行消失：固定行 -1，存储高度必须同步恢复。
	m.status.LastError = ""
	nm, _ = m.Update(tickMsg(time.Now()))
	m = nm.(model)
	if got, want := m.logs.height, m.viewportHeight(); got != want {
		t.Fatalf("错误行消失后存储高度=%d，渲染高度=%d", got, want)
	}
}

func TestModelConfigErrorViewAndQuit(t *testing.T) {
	m := newModel(nil, nil, nil, "配置文件解析失败: boom")
	m.width, m.height = 80, 24
	out := m.View()
	for _, want := range []string{"配置文件解析失败: boom", "按 q 退出"} {
		if !strings.Contains(out, want) {
			t.Fatalf("缺少 %q:\n%s", want, out)
		}
	}
	if strings.Contains(out, "中转连接") {
		t.Fatalf("配置错误时不应显示状态行:\n%s", out)
	}
	if _, cmd := m.Update(tickMsg(time.Now())); cmd == nil {
		t.Fatal("配置错误时也应继续调度 tick（无 agent 时不读状态）")
	}
	_, cmd := m.Update(keyRune('q'))
	if cmd == nil {
		t.Fatal("q 应退出")
	}
	if _, ok := cmd().(tea.QuitMsg); !ok {
		t.Fatalf("q 应返回 tea.Quit，实际 %T", cmd())
	}
}

func TestViewModelNarrowAndShortSafe(t *testing.T) {
	m := newModel(&agent.Config{Name: "box", SourcePath: "/tmp/agent-linux.json"}, nil, nil, "")
	m.status.LastError = "连接失败: boom"
	m.logs.append(logsWithText("中文日志内容"))
	m.width, m.height = 1, 1
	out := m.View()
	for _, line := range strings.Split(out, "\n") {
		if w := runewidth.StringWidth(stripSGR(line)); w > 1 {
			t.Fatalf("窄终端下固定行超宽: %q width=%d", line, w)
		}
	}
}
