//go:build windows

package main

import (
	"errors"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"sync/atomic"
	"time"

	"github.com/alpha/ada-vinci/internal/agent"
	"github.com/alpha/ada-vinci/internal/execengine"
)

// logFileLine agent-win.log 的取证行：完整时间戳 + 可选级别 + 文本。
// Info 的级别标签为空串，此时不留空档。
func logFileLine(e agent.LogEntry) string {
	line := e.Time.Format("2006-01-02 15:04:05") + "  "
	if label := agent.LevelLabel(e.Level); label != "" {
		line += label + "  "
	}
	return line + e.Text
}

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
		showFatalError("agent-win", "无法确定可执行文件路径: "+err.Error())
		os.Exit(1)
	}
	dir := filepath.Dir(exe)

	// 单实例：两个实例持同一设备 token 注册会通过 relay 的「重连顶替」
	// 互相踢下线，客户端通道反复断开。锁创建失败（如只读目录）只告警。
	lock, lockErr := agent.AcquireInstanceLock(filepath.Join(dir, filepath.Base(exe)+".lock"))
	var lockWarn string
	switch {
	case errors.Is(lockErr, agent.ErrAlreadyRunning):
		showFatalError("agent-win", "另一个 agent 实例正在运行；同一台机器只应运行一个实例。")
		os.Exit(0)
	case lockErr != nil:
		lockWarn = "警告: 无法创建单实例锁: " + lockErr.Error()
	}
	defer lock.Release()

	execengine.AgentVersion = agent.Version
	execengine.AgentName = "agent-win"

	// agentHost 统一管理生命周期：重载按钮停止旧运行、重读磁盘配置再启动，
	// 不重启进程；onTimer 只做 Snapshot 渲染。
	host := newAgentHost(dir, filepath.Base(exe), o, agent.DefaultOptions())
	host.Start()

	// 日志落盘（spec §5.2）：GUI 子系统无控制台，agent-win.log 是唯一
	// 事后取证通道；整个进程只打开一次，配置重载期间保持打开。
	// 打开失败在 UI 日志窗显式提示，不静默丢弃。
	logFile, logErr := os.OpenFile(filepath.Join(dir, "agent-win.log"),
		os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if logErr != nil {
		logFile = nil
	}

	var (
		firstTick  = true
		lastCfgErr string // 已写入日志窗的配置错误文本，避免轮询重复记录
		lastTitle  string
	)
	onTimer := func() {
		if firstTick {
			firstTick = false
			if lockWarn != "" {
				appendLogLine(lockWarn)
			}
			if logErr != nil {
				appendLogLine("日志文件打开失败: " + logErr.Error())
			}
		}

		snap := host.Snapshot()

		// 标题跟随机器名（含重载后换名）；配置错误时机器名为空，回落到
		// 无后缀标题。
		title := "agent-win"
		if snap.machine != "" {
			title = "agent-win — " + snap.machine
		}
		if title != lastTitle {
			lastTitle = title
			setWindowTitle(title)
		}

		switch {
		case snap.cfgErr != nil:
			// 配置错误：中转连接行直接显示错误文本，其余状态行留空；
			// 日志窗同步记录同一错误（同一文本只记一次）。
			if msg := snap.cfgErr.Error(); msg != lastCfgErr {
				lastCfgErr = msg
				line := "配置错误: " + msg
				setStatusLines(line, "", "", "")
				appendLogLine(line)
			}
		default:
			lastCfgErr = ""
			st := snap.status
			relay := "中转连接: " + st.State.String()
			if st.State == agent.StateReconnecting {
				relay += fmt.Sprintf("（%ds 后重试）", int(st.RetryIn.Seconds())+1)
			}
			if st.FatalErr != "" {
				relay += "  " + st.FatalErr
			}
			lastErr := ""
			if st.LastError != "" {
				lastErr = "最后错误: " + st.LastError
			}
			setStatusLines(relay,
				"本地接入: "+agent.FormatAttached(st.AttachedCount)+
					"    流量: ↑"+agent.FormatBytes(st.BytesOut)+"  ↓"+agent.FormatBytes(st.BytesIn),
				"机器: "+snap.machine+"    版本: "+agent.Version,
				lastErr)
		}

		if len(snap.logs) > 0 {
			// 一次排版追加整批日志：逐行 SendMessage 会让积压时窗口明显卡顿。
			lines := make([]string, 0, len(snap.logs))
			for _, e := range snap.logs {
				lines = append(lines, agent.FormatLogLine(e))
				if logFile != nil {
					fmt.Fprintln(logFile, logFileLine(e))
				}
			}
			appendLogLines(lines)
		}
	}

	// reloading 单飞保护：重载在途时忽略后续点击，避免快速连点排队 N 次
	// Restart（lifecycleMu 只会串行化，不会去重），拖延窗口关闭。
	var reloading atomic.Bool
	onReload := func() {
		if !reloading.CompareAndSwap(false, true) {
			return
		}
		// 重载含停止等待（上限 2s）与重新加载，不能在 UI 线程阻塞消息循环。
		go func() {
			defer reloading.Store(false)
			host.Restart()
		}()
	}

	uiErr := runUI("agent-win", onTimer, onReload)

	// 关窗即退出（spec §5.2）：host.Stop 取消运行循环并确定性等待收尾
	// （内部 2s 上限，与 Linux TUI 相同的 bounded shutdown）；UI 初始化失败
	// 路径同样适用。
	host.Stop()
	if uiErr != nil {
		// GUI 子系统没有 stderr，且日志文件可能打不开：落盘之外还要弹窗，
		// 否则进程只会以退出码 1 结束而现场无任何可读信息。
		msg := "窗口初始化失败: " + uiErr.Error()
		if logFile != nil {
			fmt.Fprintln(logFile, time.Now().Format("2006-01-02 15:04:05"), msg)
		}
		showFatalError("agent-win", msg)
	}
	if logFile != nil {
		logFile.Close()
	}
	if uiErr != nil {
		os.Exit(1)
	}
}
