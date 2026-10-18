package execengine

import (
	"context"
	"runtime"
	"sync"

	"github.com/shirou/gopsutil/v4/host"
	"github.com/shirou/gopsutil/v4/load"
	"github.com/shirou/gopsutil/v4/process"
)

// gopsutilCollector 生产采集器（gopsutil/v4，纯 Go 无 cgo）。
//
// procs 跨 ListProcesses 调用保留每个 PID 的进程对象：process.Processes() 每次
// 都构造新对象，而 Percent(0) 的瞬时百分比依赖对象内上一次 CPU 时间样本——
// 不复用对象则永远没有基准，cpu 恒为 0。首次观察到的进程按 gopsutil 语义报 0。
// 缓存对象只承载采样基准，读取一律走 WithContext(当前请求 ctx)：对象创建时
// 绑定的旧 ctx 可能已随上一次请求取消。
type gopsutilCollector struct {
	// 不用 sync.Mutex：等待者必须能被请求 ctx 取消。gopsutil 的某些调用在
	// 慢文件系统/卡死的 NFS 上可能长时间不返回，而锁内是共享采集状态，若
	// 等待者不可取消，session 取消后 goroutine 仍会挂在 Lock 上。
	semOnce sync.Once
	sem     chan struct{}
	procs   map[int32]*process.Process // 上一轮采样对象；消失的 PID 及时清理
}

// lock 获取采集权；ctx 取消时返回 false，调用方须原样返回 ctx.Err()。
func (g *gopsutilCollector) lock(ctx context.Context) bool {
	g.semOnce.Do(func() { g.sem = make(chan struct{}, 1) })
	select {
	case g.sem <- struct{}{}:
		return true
	case <-ctx.Done():
		return false
	}
}

// realCollector 生产采集器；测试不替换 Options.Collector 时使用。
var realCollector SysCollector = &gopsutilCollector{}

func (g *gopsutilCollector) ListProcesses(ctx context.Context) ([]ProcessInfo, error) {
	procs, err := process.ProcessesWithContext(ctx)
	if err != nil {
		return nil, err
	}
	if !g.lock(ctx) {
		return nil, ctx.Err()
	}
	defer func() { <-g.sem }()
	if g.procs == nil {
		g.procs = make(map[int32]*process.Process, len(procs))
	}
	seen := make(map[int32]struct{}, len(procs))
	out := make([]ProcessInfo, 0, len(procs))
	for _, p := range procs {
		seen[p.Pid] = struct{}{}
		cp := g.procs[p.Pid]
		if cp == nil {
			cp = p // 首次观察：以本对象建立 CPU 时间基准
		}
		// 注意：即使 name 读取失败也要保留缓存对象（seen 已登记），避免该 PID
		// 的 CPU 基准反复清零。
		g.procs[p.Pid] = cp
		name, err := p.NameWithContext(ctx)
		if err != nil || name == "" {
			continue // 权限受限或已退出进程跳过
		}
		cpu, _ := cp.PercentWithContext(ctx, 0) // 瞬时百分比：与保留对象上一次样本的差值
		mem, _ := p.MemoryInfoWithContext(ctx)
		var rss int64
		if mem != nil {
			rss = int64(mem.RSS)
		}
		out = append(out, ProcessInfo{PID: int(p.Pid), Name: name, CPU: cpu, MemBytes: rss})
	}
	for pid := range g.procs {
		if _, ok := seen[pid]; !ok {
			delete(g.procs, pid) // 进程已消失：清理缓存，防无界增长
		}
	}
	return out, nil
}

func (g *gopsutilCollector) KillProcess(ctx context.Context, pid int) error {
	found, err := process.PidExistsWithContext(ctx, int32(pid))
	if err != nil {
		return err
	}
	if !found {
		return errProcNotFound
	}
	return killProcessOS(pid)
}

func (g *gopsutilCollector) SystemInfo(ctx context.Context) (SysInfo, error) {
	hi, err := host.InfoWithContext(ctx)
	if err != nil {
		return SysInfo{}, err
	}
	si := SysInfo{
		OS:        runtime.GOOS,
		Arch:      runtime.GOARCH,
		Hostname:  hi.Hostname,
		UptimeSec: hi.Uptime,
	}
	// Windows 无 load average 语义：保持 nil（JSON null）。
	// 注：gopsutil v4 已将 load average 从 host 包移到 load 包（host.LoadAverage 不存在）。
	if runtime.GOOS != "windows" {
		la, err := load.AvgWithContext(ctx)
		if err == nil {
			si.LoadAvg = []float64{la.Load1, la.Load5, la.Load15}
		}
	}
	return si, nil
}
