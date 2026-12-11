package main

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/shirou/gopsutil/v4/disk"
	"github.com/shirou/gopsutil/v4/host"
	"github.com/shirou/gopsutil/v4/load"
	"github.com/shirou/gopsutil/v4/mem"
	gopsnet "github.com/shirou/gopsutil/v4/net"
)

func TestNetRate(t *testing.T) {
	cases := []struct {
		prev, cur uint64
		seconds   float64
		want      float64
	}{
		{0, 1000, 2, 500},
		{1000, 1000, 1, 0},
		{2000, 1000, 1, 0},
		{0, 1000, 0, 0},
	}
	for _, c := range cases {
		if got := netRate(c.prev, c.cur, c.seconds); got != c.want {
			t.Fatalf("netRate(%d,%d,%v)=%v, want %v", c.prev, c.cur, c.seconds, got, c.want)
		}
	}
}

func TestPercent(t *testing.T) {
	if got := percent(50, 200); got != 25 {
		t.Fatalf("percent(50,200) = %v, want 25", got)
	}
	if got := percent(1, 0); got != 0 {
		t.Fatalf("percent(1,0) = %v, want 0", got)
	}
	if got := percent(300, 200); got != 100 {
		t.Fatalf("percent(300,200) = %v, want clamp 100", got)
	}
}

// samplerFixture 提供可控时钟与假 gopsutil 采集函数。
type samplerFixture struct {
	m                       *gopsutilMetrics
	now                     time.Time
	cpuCalls, netCalls      int
	netRx, netTx            uint64
	cpuErr, memErr, diskErr error
	loadErr, netErr         error
}

func newSamplerFixture() *samplerFixture {
	f := &samplerFixture{
		now:   time.Date(2026, 12, 11, 0, 0, 0, 0, time.UTC),
		netRx: 100, netTx: 100,
	}
	f.m = &gopsutilMetrics{
		now:        func() time.Time { return f.now },
		primeDelay: 0,
		cpuPercent: func(context.Context) ([]float64, error) {
			f.cpuCalls++
			if f.cpuErr != nil {
				return nil, f.cpuErr
			}
			return []float64{10}, nil
		},
		virtualMemory: func(context.Context) (*mem.VirtualMemoryStat, error) {
			if f.memErr != nil {
				return nil, f.memErr
			}
			return &mem.VirtualMemoryStat{Total: 100, Used: 40}, nil
		},
		diskUsage: func(context.Context, string) (*disk.UsageStat, error) {
			if f.diskErr != nil {
				return nil, f.diskErr
			}
			return &disk.UsageStat{Total: 200, Used: 50}, nil
		},
		loadAvg: func(context.Context) (*load.AvgStat, error) {
			if f.loadErr != nil {
				return nil, f.loadErr
			}
			return &load.AvgStat{Load1: 1, Load5: 2, Load15: 3}, nil
		},
		netCounters: func(context.Context) ([]gopsnet.IOCountersStat, error) {
			f.netCalls++
			if f.netErr != nil {
				return nil, f.netErr
			}
			return []gopsnet.IOCountersStat{{BytesRecv: f.netRx, BytesSent: f.netTx}}, nil
		},
		hostInfo: func(context.Context) (*host.InfoStat, error) {
			return &host.InfoStat{Uptime: 42}, nil
		},
	}
	return f
}

func TestSamplerPrimeAndCache(t *testing.T) {
	f := newSamplerFixture()
	ctx := context.Background()

	m1, err := f.m.snapshot(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if f.cpuCalls != 2 {
		t.Fatalf("首次采样应调用 CPU 两次（预热+读取），得到 %d", f.cpuCalls)
	}
	if m1.CPUPercent != 10 || m1.MemPercent != 40 || m1.DiskPercent != 25 {
		t.Fatalf("指标 = %+v", m1)
	}

	f.now = f.now.Add(500 * time.Millisecond)
	m2, err := f.m.snapshot(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if f.cpuCalls != 2 || f.netCalls != 1 {
		t.Fatalf("1 秒内应命中缓存，cpu=%d net=%d", f.cpuCalls, f.netCalls)
	}
	if !m2.SampledAt.Equal(m1.SampledAt) {
		t.Fatal("缓存快照的 sampled_at 不应变化")
	}

	f.now = f.now.Add(2 * time.Second)
	if _, err := f.m.snapshot(ctx); err != nil {
		t.Fatal(err)
	}
	if f.cpuCalls != 3 || f.netCalls != 2 {
		t.Fatalf("超过 TTL 应重新采样，cpu=%d net=%d", f.cpuCalls, f.netCalls)
	}
}

func TestSamplerNetworkRate(t *testing.T) {
	f := newSamplerFixture()
	ctx := context.Background()
	if _, err := f.m.snapshot(ctx); err != nil {
		t.Fatal(err)
	}

	f.netRx, f.netTx = 1100, 600
	f.now = f.now.Add(2 * time.Second)
	m, err := f.m.snapshot(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if m.NetRxPerSec != 500 || m.NetTxPerSec != 250 {
		t.Fatalf("速率 = rx %v tx %v, want 500/250", m.NetRxPerSec, m.NetTxPerSec)
	}
}

func TestSamplerFailureIsolation(t *testing.T) {
	f := newSamplerFixture()
	f.loadErr = errors.New("load")
	f.netErr = errors.New("net")
	m, err := f.m.snapshot(context.Background())
	if err != nil {
		t.Fatalf("负载/网络失败不应致命: %v", err)
	}
	if m.LoadAvailable || m.NetAvailable {
		t.Fatalf("可用标记 = load %v net %v", m.LoadAvailable, m.NetAvailable)
	}
	if !m.CPUAvailable || m.MemPercent != 40 || m.DiskPercent != 25 {
		t.Fatalf("核心指标应仍可用: %+v", m)
	}

	f2 := newSamplerFixture()
	f2.cpuErr = errors.New("cpu")
	if _, err := f2.m.snapshot(context.Background()); err == nil {
		t.Fatal("CPU 失败应返回错误")
	}
}

func TestSamplerLockCancel(t *testing.T) {
	m := &gopsutilMetrics{}
	if !m.lock(context.Background()) {
		t.Fatal("首次 lock 应成功")
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if m.lock(ctx) {
		t.Fatal("ctx 取消后不应获得锁")
	}
	m.unlock()
	if !m.lock(context.Background()) {
		t.Fatal("释放后应能再次获得锁")
	}
	m.unlock()
}
