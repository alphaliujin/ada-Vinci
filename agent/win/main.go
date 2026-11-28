//go:build windows

package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"time"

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
	execengine.AgentName = "agent-win"

	// spec §5.2：标题 agent-win — <machineName>（em dash U+2014）。
	title := "agent-win"
	if cfgErr == nil && cfg.Name != "" {
		title = "agent-win — " + cfg.Name
	}

	var (
		ag      *agent.Agent
		cancel  context.CancelFunc
		logFile *os.File
		logErr  error
	)
	runDone := make(chan error, 1)
	if cfgErr == nil {
		ag = agent.New(cfg, agent.DefaultOptions())
		ag.Logs().Push("配置: " + cfg.SourcePath)
		var ctx context.Context
		ctx, cancel = context.WithCancel(context.Background())
		go func() { runDone <- ag.Run(ctx) }()

		// 日志落盘（spec §5.2）：GUI 子系统无控制台，agent-win.log 是唯一
		// 事后取证通道；打开失败在 UI 日志窗显式提示，不静默丢弃。
		logFile, logErr = os.OpenFile(filepath.Join(dir, "agent-win.log"),
			os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
		if logErr != nil {
			logFile = nil
		}
	}

	// 零值 Status 与 agent 初始态（StateConnecting == 0）相同，必须用哨兵
	// 保证首次 tick 无条件渲染，否则「中转连接: …」占位会滞留到首次状态变化。
	lastStatus := agent.Status{State: agent.RelayState(-1)}
	firstTick := true
	onTimer := func() {
		if firstTick {
			firstTick = false
			switch {
			case cfgErr != nil:
				// spec §5.4：状态区直接显示错误文本，日志窗同步记录，不发起连接。
				line := "配置错误: " + cfgErr.Error()
				setStatusLines(line, "本地接入: 0")
				appendLogLine(line)
			case logErr != nil:
				appendLogLine("日志文件打开失败: " + logErr.Error())
			}
		}
		if ag == nil {
			return
		}
		if st := ag.Status(); st != lastStatus {
			relayLine := "中转连接: " + st.State.String()
			if st.State == agent.StateReconnecting {
				relayLine += fmt.Sprintf("（%ds 后重试）", int(st.RetryIn.Seconds())+1)
			}
			if st.FatalErr != "" {
				relayLine += "  " + st.FatalErr
			}
			setStatusLines(relayLine, fmt.Sprintf("本地接入: %d 台客户端", st.AttachedCount))
			lastStatus = st
		}
		for _, e := range ag.Logs().DrainAll() {
			appendLogLine(e.Text)
			if logFile != nil {
				fmt.Fprintln(logFile, time.Now().Format("15:04:05"), e.Text)
			}
		}
	}

	uiErr := runUI(title, onTimer)

	// 关窗即退出（spec §5.2）：cancel ctx 并确定性等待运行循环收尾（2s 上限，
	// 与 Linux TUI 相同的 bounded shutdown 模式）；UI 初始化失败路径同样适用。
	if cancel != nil {
		cancel()
		select {
		case <-runDone:
		case <-time.After(2 * time.Second):
		}
	}
	if uiErr != nil && logFile != nil {
		// GUI 子系统没有 stderr：初始化失败只能落到日志文件。
		fmt.Fprintln(logFile, time.Now().Format("2006-01-02 15:04:05"), "窗口初始化失败:", uiErr)
	}
	if logFile != nil {
		logFile.Close()
	}
	if uiErr != nil {
		os.Exit(1)
	}
}
