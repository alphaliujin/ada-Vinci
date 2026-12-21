package main

import (
	"context"
	"errors"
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
	flag.StringVar(&o.Name, "name", "", "机器名覆盖")
	flag.Parse()
	// 凭据不经 argv 传递（避免被同机进程从 ps / cmdline 读取）。
	o.Token = os.Getenv("ADA_AGENT_TOKEN")

	// 配置与锁都以可执行文件所在目录为基准：取不到路径必须显式失败，
	// 否则会退化成相对当前目录解析，加载到无关（甚至他人放置的）配置。
	exe, err := os.Executable()
	if err != nil {
		fmt.Fprintln(os.Stderr, "无法确定可执行文件路径:", err)
		os.Exit(1)
	}
	dir := filepath.Dir(exe)

	// 单实例：两个实例持同一设备 token 注册会通过 relay 的「重连顶替」
	// 互相踢下线，客户端通道反复断开。锁创建失败（如只读目录）只告警。
	lock, lockErr := agent.AcquireInstanceLock(filepath.Join(dir, filepath.Base(exe)+".lock"))
	switch {
	case errors.Is(lockErr, agent.ErrAlreadyRunning):
		fmt.Fprintln(os.Stderr, "另一个 agent 实例正在运行；同一可执行文件只允许一个实例")
		os.Exit(0)
	case lockErr != nil:
		fmt.Fprintln(os.Stderr, "警告: 无法创建单实例锁:", lockErr)
	}
	defer lock.Release()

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
