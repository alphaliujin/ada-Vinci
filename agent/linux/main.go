package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"time"

	tea "github.com/charmbracelet/bubbletea"

	"github.com/alpha/ada-vinci/internal/agent"
	"github.com/alpha/ada-vinci/internal/execengine"
)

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

	var m model
	runDone := make(chan struct{})
	if cfgErr != nil {
		m = newModel(nil, nil, nil, cfgErr.Error())
	} else {
		ctx, cancel := context.WithCancel(context.Background())
		a := agent.New(cfg, agent.DefaultOptions())
		a.Logs().Push("配置: " + cfg.SourcePath)
		m = newModel(cfg, a, cancel, "")
		go func() {
			_ = a.Run(ctx)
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
