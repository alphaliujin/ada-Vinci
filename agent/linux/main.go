package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	tea "github.com/charmbracelet/bubbletea"

	"github.com/alpha/ada-vinci/internal/agent"
	"github.com/alpha/ada-vinci/internal/execengine"
)

type tickMsg time.Time

type snapshotMsg struct {
	status agent.Status
	logs   []string
}

type model struct {
	status agent.Status
	logs   []string
	maxLog int
	err    string // 配置错误（不启动 agent）
	agent  *agent.Agent
	cancel context.CancelFunc
}

func (m model) Init() tea.Cmd {
	return tea.Tick(250*time.Millisecond, func(t time.Time) tea.Msg { return tickMsg(t) })
}

func (m model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case tickMsg:
		if m.agent != nil {
			st := m.agent.Status()
			entries := m.agent.Logs().DrainAll()
			m.status = st
			if len(entries) > 0 {
				for _, e := range entries {
					m.logs = append(m.logs, e.Text)
				}
				if overflow := len(m.logs) - m.maxLog; overflow > 0 {
					m.logs = m.logs[overflow:]
				}
			}
		}
		return m, tea.Tick(250*time.Millisecond, func(t time.Time) tea.Msg { return tickMsg(t) })
	case tea.KeyMsg:
		switch msg.String() {
		case "q", "ctrl+c":
			return m, tea.Quit
		}
	}
	return m, nil
}

func (m model) View() string {
	var b strings.Builder
	if m.err != "" {
		b.WriteString("配置错误: " + m.err + "\n按 q 退出\n")
		return b.String()
	}
	b.WriteString("中转连接: " + m.status.State.String())
	if m.status.State == agent.StateReconnecting {
		b.WriteString(fmt.Sprintf("（%ds 后重试）", int(m.status.RetryIn.Seconds())+1))
	}
	if m.status.FatalErr != "" {
		b.WriteString("  错误: " + m.status.FatalErr)
	}
	b.WriteString("\n")
	b.WriteString(fmt.Sprintf("本地接入: %d 台客户端\n", m.status.AttachedCount))
	b.WriteString(strings.Repeat("─", 40) + "\n")
	for _, l := range m.logs {
		b.WriteString(l + "\n")
	}
	return b.String()
}

func main() {
	var o agent.Overrides
	flag.StringVar(&o.ConfigPath, "config", "", "配置文件路径（默认 exe 同名 .json；旧名 ada-agent.json 兼容）")
	flag.StringVar(&o.Relay, "relay", "", "relay base URL 覆盖")
	flag.StringVar(&o.Token, "token", "", "token 覆盖")
	flag.StringVar(&o.Name, "name", "", "机器名覆盖")
	flag.Parse()

	exe, _ := os.Executable()
	dir := filepath.Dir(exe)
	cfg, cfgErr := agent.LoadConfig(dir, filepath.Base(exe), o)

	execengine.AgentVersion = agent.Version
	execengine.AgentName = "agent-linux"

	m := model{maxLog: 1000}
	runDone := make(chan struct{})
	if cfgErr != nil {
		m.err = cfgErr.Error()
	} else {
		ctx, cancel := context.WithCancel(context.Background())
		m.agent = agent.New(cfg, agent.DefaultOptions())
		m.agent.Logs().Push("配置: " + cfg.SourcePath)
		m.cancel = cancel
		go func() {
			_ = m.agent.Run(ctx)
			close(runDone)
		}()
	}

	p := tea.NewProgram(m)
	finalModel, err := p.Run()
	if err == nil {
		m = finalModel.(model)
	}
	// 退出 TUI 后关闭 agent，并确定性等待运行循环收尾（有界 2s）。
	if m.cancel != nil {
		m.cancel()
		select {
		case <-runDone:
		case <-time.After(2 * time.Second):
		}
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "TUI 运行失败:", err)
		os.Exit(1)
	}
}
