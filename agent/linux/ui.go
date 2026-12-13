package main

import (
	"context"
	"fmt"
	"strings"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	"github.com/mattn/go-runewidth"

	"github.com/alpha/ada-vinci/internal/agent"
)

// tickMsg 250ms UI 轮询：拉取 agent 状态快照与增量日志。
type tickMsg time.Time

const (
	tickInterval = 250 * time.Millisecond
	logCapacity  = 1000
	timestampLen = len("15:04:05")
)

// 终端样式：状态绿/橙/灰，日志 Error 红 / Warn 黄，时间戳与分隔线暗色。
// lipgloss 按输出终端自动降级；非 TTY（测试、重定向）下输出纯文本。
var (
	styleTitle  = lipgloss.NewStyle().Bold(true)
	styleDim    = lipgloss.NewStyle().Foreground(lipgloss.Color("8"))
	styleGreen  = lipgloss.NewStyle().Foreground(lipgloss.Color("2"))
	styleOrange = lipgloss.NewStyle().Foreground(lipgloss.Color("208"))
	styleGray   = styleDim // 与 styleDim 同为灰色（8），别名避免两处定义分叉。
	styleYellow = lipgloss.NewStyle().Foreground(lipgloss.Color("3"))
	styleRed    = lipgloss.NewStyle().Foreground(lipgloss.Color("1"))
)

// model bubbletea 模型：固定头（标题/状态/可选最后错误）+ 日志视口 + 固定脚部。
type model struct {
	cfg    *agent.Config
	agent  *agent.Agent
	cancel context.CancelFunc
	err    string // 配置错误（不启动 agent，仅展示错误）

	status agent.Status
	logs   logView

	width  int
	height int
	help   bool
}

// newModel 构造 TUI 模型；err 非空时进入配置错误视图，不读取 agent。
func newModel(cfg *agent.Config, a *agent.Agent, cancel context.CancelFunc, err string) model {
	return model{
		cfg:    cfg,
		agent:  a,
		cancel: cancel,
		err:    err,
		logs:   newLogView(logCapacity),
	}
}

func (m model) Init() tea.Cmd {
	return tea.Batch(tea.WindowSize(), tickCmd())
}

// tickCmd 调度下一次状态/日志轮询。
func tickCmd() tea.Cmd {
	return tea.Tick(tickInterval, func(t time.Time) tea.Msg { return tickMsg(t) })
}

func (m model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case tea.WindowSizeMsg:
		m.width, m.height = msg.Width, msg.Height
		m.logs.setSize(m.contentWidth(), m.viewportHeight())
		return m, nil
	case tickMsg:
		if m.agent != nil {
			m.status = m.agent.Status()
			m.logs.append(m.agent.Logs().DrainAll())
		}
		// 状态可能刚切换出/收起「最后错误」行，固定行数随之变化。必须同步存储的
		// 视口高度，否则 g/PgUp/PgDn 会按旧高度钳制，比 View 的渲染高度差一行。
		m.logs.setSize(m.contentWidth(), m.viewportHeight())
		return m, tickCmd()
	case tea.KeyMsg:
		key := msg.String()
		if key == "q" || key == "ctrl+c" {
			return m, tea.Quit
		}
		if m.err != "" {
			return m, nil // 配置错误视图只响应退出。
		}
		switch key {
		case "up", "k":
			m.logs.scrollUp(1)
		case "down", "j":
			m.logs.scrollDown(1)
		case "pgup":
			m.logs.scrollUp(m.viewportHeight())
		case "pgdown":
			m.logs.scrollDown(m.viewportHeight())
		case "g":
			m.logs.toTop()
		case "G":
			m.logs.toBottom()
		case "f":
			m.logs.toggleFollow()
		case "?":
			m.help = !m.help
		}
		return m, nil
	}
	return m, nil
}

func (m model) View() string {
	width := m.contentWidth()
	if m.err != "" {
		lines := []string{
			styleRed.Render(truncateToWidth("配置错误: "+m.err, width)),
			styleDim.Render(truncateToWidth("按 q 退出", width)),
		}
		return strings.Join(lines, "\n")
	}

	height := m.viewportHeight()
	m.logs.setSize(width, height) // View 为值接收者，仅作用于本次渲染副本。

	lines := make([]string, 0, height+5)
	lines = append(lines, m.titleLine(width), m.statusLine(width))
	if m.status.LastError != "" {
		lines = append(lines, m.lastErrorLine(width))
	}
	sep := styleDim.Render(truncateToWidth(strings.Repeat("─", width), width))
	lines = append(lines, sep)
	visible := m.logs.visible()
	for i := 0; i < height; i++ {
		if i < len(visible) {
			lines = append(lines, renderLogLine(visible[i], width))
		} else {
			lines = append(lines, "") // 日志不足一屏时补空行，保持脚部贴底。
		}
	}
	lines = append(lines, sep, styleDim.Render(truncateToWidth(m.footerText(), width)))
	return strings.Join(lines, "\n")
}

// contentWidth 终端宽度未知（首个 WindowSizeMsg 之前）时按 80 列渲染。
func (m model) contentWidth() int {
	if m.width <= 0 {
		return 80
	}
	return m.width
}

// fixedLines 固定头/分隔线/脚部占用的行数（不含日志视口）。
func (m model) fixedLines() int {
	n := 5 // 标题 + 状态 + 两条分隔线 + 脚部
	if m.status.LastError != "" {
		n++
	}
	return n
}

// viewportHeight 日志视口高度：终端高度减固定行，至少 1 行。
func (m model) viewportHeight() int {
	h := m.height - m.fixedLines()
	if h < 1 {
		h = 1
	}
	return h
}

// titleLine 首行：左侧 `agent-linux <version> — <name>`，右侧右对齐配置路径。
func (m model) titleLine(width int) string {
	version := agent.Version
	if version == "" {
		version = "dev"
	}
	name := ""
	var right string
	if m.cfg != nil {
		name = m.cfg.Name
		if m.cfg.SourcePath != "" {
			right = "配置: " + m.cfg.SourcePath
		}
	}
	left := "agent-linux " + version + " — " + name
	if right == "" {
		return styleTitle.Render(truncateToWidth(left, width))
	}
	gap := width - runewidth.StringWidth(left) - runewidth.StringWidth(right)
	if gap < 1 {
		return truncateToWidth(left+"  "+right, width)
	}
	return styleTitle.Render(left) + strings.Repeat(" ", gap) + styleDim.Render(right)
}

// statusLine 第二行：中转连接状态 + 本地接入台数 + 流量（↑发送 ↓接收）。
func (m model) statusLine(width int) string {
	relay := "中转连接: " + m.status.State.String()
	if m.status.State == agent.StateReconnecting {
		relay += fmt.Sprintf("（%ds 后重试）", retrySeconds(m.status.RetryIn))
	}
	if m.status.FatalErr != "" {
		relay += "  错误: " + m.status.FatalErr
	}
	attached := "本地接入: " + agent.FormatAttached(m.status.AttachedCount)
	traffic := "流量: ↑" + agent.FormatBytes(m.status.BytesOut) + "  ↓" + agent.FormatBytes(m.status.BytesIn)
	line := truncateToWidth(relay+"    "+attached+"    "+traffic, width)
	if strings.HasPrefix(line, relay) {
		return m.renderRelay(relay) + line[len(relay):]
	}
	return line
}

// renderRelay 按连接状态着色；着色在截断之后进行，不改变可见列宽。
func (m model) renderRelay(s string) string {
	switch m.status.State {
	case agent.StateConnected:
		return styleGreen.Render(s)
	case agent.StateReconnecting:
		return styleOrange.Render(s)
	case agent.StateStopped:
		return styleGray.Render(s)
	default:
		return styleDim.Render(s)
	}
}

// retrySeconds 重连倒计时向上取整，至少 1 秒。
func retrySeconds(d time.Duration) int {
	secs := int((d + time.Second - 1) / time.Second)
	if secs < 1 {
		secs = 1
	}
	return secs
}

func (m model) lastErrorLine(width int) string {
	const label = "最后错误: "
	line := truncateToWidth(label+m.status.LastError, width)
	if strings.HasPrefix(line, label) {
		return styleYellow.Render(label) + line[len(label):]
	}
	return line
}

func (m model) footerText() string {
	if m.help {
		return "q 退出 · ↑/k 上滚 · ↓/j 下滚 · PgUp/PgDn 翻页 · g 顶部 · G 底部 · f 跟随 · ? 收起帮助"
	}
	follow := "开"
	if !m.logs.follow {
		follow = "关"
	}
	s := "↑↓/PgUp/PgDn 滚动 · f 跟随: " + follow + " · ? 帮助 · q 退出"
	if !m.logs.follow {
		s += fmt.Sprintf(" · 已暂停 · %d 条新日志", m.logs.newCount())
	}
	return s
}

// splitLogPrefix 把一行日志拆成「时间戳前缀」与「其余内容」，两段各自按宽度
// 预算截断。时间戳固定为 ASCII 的 HH:MM:SS，因此前缀必须从原文按字节取；
// 对截断后的字符串再切字节会把 '…' 切开，着色后两段被 ANSI 序列隔开，
// 终端会看到断裂的多字节字符。
func splitLogPrefix(line string, width int) (ts, rest string) {
	if width <= 0 {
		return "", ""
	}
	if width < timestampLen || len(line) < timestampLen {
		return "", truncateToWidth(line, width)
	}
	if width == timestampLen {
		return line[:timestampLen], ""
	}
	return line[:timestampLen], truncateToWidth(line[timestampLen:], width-timestampLen)
}

// sanitizeLogText 把控制字符替换为 '?'：远端错误/拨号地址可能含 ESC/BEL，
// 原样渲染会在终端执行 OSC/CSI 转义（剪贴板写入、标题伪造等）。
func sanitizeLogText(s string) string {
	return strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f || (r >= 0x80 && r <= 0x9f) {
			return '?'
		}
		return r
	}, s)
}

// renderLogLine 单条日志：时间戳暗色，Error 红 / Warn 黄 / Info 默认；
// 先按显示宽度截断纯文本，再着色，避免 ANSI 序列影响宽度计算。
func renderLogLine(e agent.LogEntry, width int) string {
	ts, rest := splitLogPrefix(sanitizeLogText(agent.FormatLogLine(e)), width)
	if ts == "" && rest == "" {
		return ""
	}
	var b strings.Builder
	if ts != "" {
		b.WriteString(styleDim.Render(ts))
	}
	switch e.Level {
	case agent.LogError:
		b.WriteString(styleRed.Render(rest))
	case agent.LogWarn:
		b.WriteString(styleYellow.Render(rest))
	default:
		b.WriteString(rest)
	}
	return b.String()
}
