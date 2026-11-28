package main

import (
	"context"
	"sync"
	"time"

	"github.com/alpha/ada-vinci/internal/agent"
)

// hostSnapshot agent host 的一次性快照（UI 轮询渲染用）。
type hostSnapshot struct {
	status     agent.Status
	logs       []agent.LogEntry
	cfgErr     error
	machine    string
	version    string
	configPath string
}

// agentHost 管理 agent 生命周期，使 UI 可以在不重启进程的前提下重载配置。
//
// 锁的职责划分：
//   - mu 保护全部可变字段（ag/cancel/done/cfgErr/machine/version/configPath/
//     pending），临界区只做指针与字段拷贝，绝不等待运行循环。
//   - lifecycleMu 只串行化生命周期迁移（Start/Restart/Stop），不保护任何字段；
//     Snapshot 不获取它，因此 UI 轮询永远不会被生命周期操作阻塞。
type agentHost struct {
	// 构造后不可变。
	dir       string
	exeName   string
	overrides agent.Overrides
	opts      agent.Options

	// lifecycleMu 防止重叠的 Restart 交错安装运行循环而遗留旧 goroutine。
	lifecycleMu sync.Mutex

	mu         sync.Mutex
	ag         *agent.Agent
	cancel     context.CancelFunc
	done       chan struct{}
	cfgErr     error
	machine    string
	version    string
	configPath string
	// pending 是 host 级日志（如停止超时）：旧 agent 的队列会随指针一起丢弃，
	// 超时提示必须经这里由下一次 Snapshot 交给 UI。
	pending []agent.LogEntry
}

func newAgentHost(dir, exeName string, overrides agent.Overrides, opts agent.Options) *agentHost {
	return &agentHost{dir: dir, exeName: exeName, overrides: overrides, opts: opts}
}

// Start 加载配置并启动 agent。配置错误记录到 cfgErr 并清空旧状态，
// 不发起连接；成功则把配置路径记入 agent 日志后开始运行循环。
func (h *agentHost) Start() {
	h.lifecycleMu.Lock()
	defer h.lifecycleMu.Unlock()
	// 防御：重复 Start 不得遗留上一轮运行循环。
	h.stop()
	h.start()
}

// Restart 先停止当前运行，再按磁盘上的最新配置重新启动（UI 重载按钮调用）。
func (h *agentHost) Restart() {
	h.lifecycleMu.Lock()
	defer h.lifecycleMu.Unlock()
	h.stop()
	h.start()
}

// Stop 取消运行循环并确定性等待其收尾（最多 2s）。等待在锁外进行：
// Snapshot 在停止过程中仍可立即返回，不得持锁等待 agent。
func (h *agentHost) Stop() {
	h.lifecycleMu.Lock()
	defer h.lifecycleMu.Unlock()
	h.stop()
}

// start 启动一轮新运行；调用方必须持有 lifecycleMu。
func (h *agentHost) start() {
	cfg, err := agent.LoadConfig(h.dir, h.exeName, h.overrides)
	if err != nil {
		h.mu.Lock()
		h.ag = nil
		h.cancel = nil
		h.done = nil
		h.cfgErr = err
		h.machine = ""
		h.version = ""
		h.configPath = ""
		h.mu.Unlock()
		return
	}

	ag := agent.New(cfg, h.opts)
	ag.Logs().Push("配置: " + cfg.SourcePath)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		_ = ag.Run(ctx)
		close(done)
	}()

	h.mu.Lock()
	h.ag = ag
	h.cancel = cancel
	h.done = done
	h.cfgErr = nil
	h.machine = cfg.Name
	h.version = agent.Version
	h.configPath = cfg.SourcePath
	h.mu.Unlock()
}

// stop 停止当前运行并在锁外等待其收尾；调用方必须持有 lifecycleMu。
// lifecycleMu 保证等待期间不会有其他生命周期迁移，返回后的清理不会误清新运行。
func (h *agentHost) stop() {
	h.mu.Lock()
	ag, cancel, done := h.ag, h.cancel, h.done
	h.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	timedOut := false
	if done != nil {
		select {
		case <-done:
		case <-time.After(2 * time.Second):
			// Stop 有界：超时后放弃等待，但必须留下痕迹，否则 UI 只看到已停止。
			timedOut = true
		}
	}

	h.mu.Lock()
	if timedOut && ag != nil {
		h.pending = append(h.pending, agent.LogEntry{
			Time:  time.Now(),
			Level: agent.LogWarn,
			Text:  "停止超时，运行循环仍在退出",
		})
	}
	h.ag = nil
	h.cancel = nil
	h.done = nil
	h.mu.Unlock()
}

// Snapshot 返回一次快照：锁内只拷贝 agent 指针与静态字段，Status/DrainAll
// 在锁外调用，不把 host 锁跨到 agent 调用上。
func (h *agentHost) Snapshot() hostSnapshot {
	h.mu.Lock()
	snap := hostSnapshot{
		cfgErr:     h.cfgErr,
		machine:    h.machine,
		version:    h.version,
		configPath: h.configPath,
		logs:       h.pending,
	}
	h.pending = nil
	ag := h.ag
	h.mu.Unlock()

	if ag != nil {
		snap.status = ag.Status()
		snap.logs = append(snap.logs, ag.Logs().DrainAll()...)
	}
	return snap
}
