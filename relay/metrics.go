package main

import (
	"context"
	"fmt"
	"math"
	"net/http"
	"sync"
	"time"

	"github.com/shirou/gopsutil/v4/cpu"
	"github.com/shirou/gopsutil/v4/disk"
	"github.com/shirou/gopsutil/v4/host"
	"github.com/shirou/gopsutil/v4/load"
	"github.com/shirou/gopsutil/v4/mem"
	gopsnet "github.com/shirou/gopsutil/v4/net"
)

const (
	metricsCacheTTL   = time.Second
	metricsPrimeDelay = 200 * time.Millisecond
)

// hostMetrics 是概览页展示的整机指标快照；字节数均为 uint64。
type hostMetrics struct {
	CPUPercent    float64 `json:"cpu_percent"`
	CPUAvailable  bool    `json:"cpu_available"`
	Load1         float64 `json:"load1"`
	Load5         float64 `json:"load5"`
	Load15        float64 `json:"load15"`
	LoadAvailable bool    `json:"load_available"`

	MemTotal   uint64  `json:"mem_total"`
	MemUsed    uint64  `json:"mem_used"`
	MemPercent float64 `json:"mem_percent"`

	DiskTotal   uint64  `json:"disk_total"`
	DiskUsed    uint64  `json:"disk_used"`
	DiskPercent float64 `json:"disk_percent"`

	NetRxPerSec  float64 `json:"net_rx_per_sec"`
	NetTxPerSec  float64 `json:"net_tx_per_sec"`
	NetRxTotal   uint64  `json:"net_rx_total"`
	NetTxTotal   uint64  `json:"net_tx_total"`
	NetAvailable bool    `json:"net_available"`

	UptimeSeconds uint64    `json:"uptime_seconds"`
	SampledAt     time.Time `json:"sampled_at"`
}

// hostMetricsSampler 抽象便于测试注入，不依赖真实机器负载。
type hostMetricsSampler interface {
	snapshot(ctx context.Context) (hostMetrics, error)
}

// gopsutilMetrics 是生产采集器：按需采样，1 秒内复用缓存。
// 用带缓冲 channel 而不是 sync.Mutex，等待采样锁的请求可以被 ctx 取消
// （与 internal/execengine 的 gopsutilCollector 保持同一约定）。
type gopsutilMetrics struct {
	semOnce sync.Once
	sem     chan struct{}

	cached   hostMetrics
	cachedAt time.Time

	lastNetRx uint64
	lastNetTx uint64
	lastNetAt time.Time

	cpuPrimed bool

	now        func() time.Time
	primeDelay time.Duration

	cpuPercent    func(context.Context) ([]float64, error)
	virtualMemory func(context.Context) (*mem.VirtualMemoryStat, error)
	diskUsage     func(context.Context, string) (*disk.UsageStat, error)
	loadAvg       func(context.Context) (*load.AvgStat, error)
	netCounters   func(context.Context) ([]gopsnet.IOCountersStat, error)
	hostInfo      func(context.Context) (*host.InfoStat, error)
}

func newGopsutilMetrics() *gopsutilMetrics {
	return &gopsutilMetrics{
		now:        time.Now,
		primeDelay: metricsPrimeDelay,
		cpuPercent: func(ctx context.Context) ([]float64, error) {
			return cpu.PercentWithContext(ctx, 0, false)
		},
		virtualMemory: mem.VirtualMemoryWithContext,
		diskUsage:     disk.UsageWithContext,
		loadAvg:       load.AvgWithContext,
		netCounters: func(ctx context.Context) ([]gopsnet.IOCountersStat, error) {
			return gopsnet.IOCountersWithContext(ctx, false)
		},
		hostInfo: host.InfoWithContext,
	}
}

// lock 获取采样权；ctx 取消时返回 false，避免请求取消后仍挂在锁上。
func (g *gopsutilMetrics) lock(ctx context.Context) bool {
	g.semOnce.Do(func() { g.sem = make(chan struct{}, 1) })
	select {
	case g.sem <- struct{}{}:
		return true
	case <-ctx.Done():
		return false
	}
}

func (g *gopsutilMetrics) unlock() { <-g.sem }

func (g *gopsutilMetrics) snapshot(ctx context.Context) (hostMetrics, error) {
	if !g.lock(ctx) {
		return hostMetrics{}, ctx.Err()
	}
	defer g.unlock()

	now := g.now()
	if !g.cachedAt.IsZero() && now.Sub(g.cachedAt) < metricsCacheTTL {
		return g.cached, nil
	}

	var m hostMetrics
	m.SampledAt = now.UTC()

	if !g.cpuPrimed {
		// 首次调用只建立 gopsutil 的 CPU 时间基准，等一小段再取差值，
		// 避免首屏永远显示 0%。
		if _, err := g.cpuPercent(ctx); err != nil {
			return hostMetrics{}, fmt.Errorf("采集 CPU: %w", err)
		}
		select {
		case <-time.After(g.primeDelay):
		case <-ctx.Done():
			return hostMetrics{}, ctx.Err()
		}
		g.cpuPrimed = true
	}
	percents, err := g.cpuPercent(ctx)
	if err != nil {
		return hostMetrics{}, fmt.Errorf("采集 CPU: %w", err)
	}
	if len(percents) > 0 {
		m.CPUPercent = round1(percents[0])
		m.CPUAvailable = true
	}

	vm, err := g.virtualMemory(ctx)
	if err != nil {
		return hostMetrics{}, fmt.Errorf("采集内存: %w", err)
	}
	m.MemTotal = vm.Total
	m.MemUsed = vm.Used
	m.MemPercent = percent(vm.Used, vm.Total)

	du, err := g.diskUsage(ctx, "/")
	if err != nil {
		return hostMetrics{}, fmt.Errorf("采集磁盘: %w", err)
	}
	m.DiskTotal = du.Total
	m.DiskUsed = du.Used
	m.DiskPercent = percent(du.Used, du.Total)

	// 负载与网络失败不致命：对应 available=false，其余指标照常返回。
	if la, err := g.loadAvg(ctx); err == nil {
		m.Load1 = round2(la.Load1)
		m.Load5 = round2(la.Load5)
		m.Load15 = round2(la.Load15)
		m.LoadAvailable = true
	}

	if counters, err := g.netCounters(ctx); err == nil && len(counters) > 0 {
		var rx, tx uint64
		for _, c := range counters {
			rx += c.BytesRecv
			tx += c.BytesSent
		}
		m.NetRxTotal = rx
		m.NetTxTotal = tx
		m.NetAvailable = true
		if !g.lastNetAt.IsZero() {
			seconds := now.Sub(g.lastNetAt).Seconds()
			m.NetRxPerSec = netRate(g.lastNetRx, rx, seconds)
			m.NetTxPerSec = netRate(g.lastNetTx, tx, seconds)
		}
		g.lastNetRx = rx
		g.lastNetTx = tx
		g.lastNetAt = now
	}

	if hi, err := g.hostInfo(ctx); err == nil {
		m.UptimeSeconds = hi.Uptime
	}

	g.cached = m
	g.cachedAt = now
	return m, nil
}

// netRate 返回两次累计计数之间的每秒速率；计数器回绕或零间隔按 0 处理。
func netRate(prev, cur uint64, seconds float64) float64 {
	if seconds <= 0 || cur < prev {
		return 0
	}
	return float64(cur-prev) / seconds
}

// percent 返回保留 1 位小数的百分比，并 clamp 到 [0,100]；total 为 0 时返回 0。
func percent(used, total uint64) float64 {
	if total == 0 {
		return 0
	}
	v := float64(used) / float64(total) * 100
	if v < 0 {
		return 0
	}
	if v > 100 {
		return 100
	}
	return round1(v)
}

func round1(v float64) float64 { return math.Round(v*10) / 10 }
func round2(v float64) float64 { return math.Round(v*100) / 100 }

// handleHostMetrics 返回当前整机指标快照；采集失败返回 500，不泄露内部错误。
func (s *Server) handleHostMetrics(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), 3*time.Second)
	defer cancel()
	m, err := s.metrics.snapshot(ctx)
	if err != nil {
		s.log.Warn("采集主机指标失败", "err", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "metrics unavailable"})
		return
	}
	writeJSON(w, http.StatusOK, m)
}
