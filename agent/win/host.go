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
// 所有可变字段由 mu 保护；agent 自身的 Status/DrainAll 在锁外调用，
// 避免 UI 轮询与后台 Restart 互相阻塞（见 Snapshot）。
type agentHost struct {
	// 构造后不可变。
	dir       string
	exeName   string
	overrides agent.Overrides
	opts      agent.Options

	mu         sync.Mutex
	ag         *agent.Agent
	cancel     context.CancelFunc
	done       chan struct{}
	cfgErr     error
	machine    string
	version    string
	configPath string
}

func newAgentHost(dir, exeName string, overrides agent.Overrides, opts agent.Options) *agentHost {
	return &agentHost{dir: dir, exeName: exeName, overrides: overrides, opts: opts}
}

// Start 加载配置并启动 agent。配置错误记录到 cfgErr 并清空旧状态，
// 不发起连接；成功则把配置路径记入 agent 日志后开始运行循环。
func (h *agentHost) Start() {
	// 防御：重复 Start 不得遗留上一轮运行循环（Restart 已先 Stop，此调用为空操作）。
	h.Stop()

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

// Restart 先停止当前运行，再按磁盘上的最新配置重新启动（UI 重载按钮调用）。
func (h *agentHost) Restart() {
	h.Stop()
	h.Start()
}

// Stop 取消运行循环并确定性等待其收尾（最多 2s）。等待在锁外进行：
// Snapshot 在停止过程中仍可立即返回，不得持锁等待 agent。
func (h *agentHost) Stop() {
	h.mu.Lock()
	cancel, done := h.cancel, h.done
	h.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if done != nil {
		select {
		case <-done:
		case <-time.After(2 * time.Second):
		}
	}

	h.mu.Lock()
	// 只清理本次停止的运行：并发 Restart 可能已在等待期间装入新 agent，
	// 按 done 同一性判断，避免误清后启动的运行。
	if h.done == done {
		h.ag = nil
		h.cancel = nil
		h.done = nil
	}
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
	}
	ag := h.ag
	h.mu.Unlock()

	if ag != nil {
		snap.status = ag.Status()
		snap.logs = ag.Logs().DrainAll()
	}
	return snap
}
