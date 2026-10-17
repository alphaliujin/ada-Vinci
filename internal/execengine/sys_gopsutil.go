package execengine

import (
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
type gopsutilCollector struct {
	mu    sync.Mutex
	procs map[int32]*process.Process // 上一轮采样对象；消失的 PID 及时清理
}

// realCollector 生产采集器；测试不替换 Options.Collector 时使用。
var realCollector SysCollector = &gopsutilCollector{}

func (g *gopsutilCollector) ListProcesses() ([]ProcessInfo, error) {
	procs, err := process.Processes()
	if err != nil {
		return nil, err
	}
	g.mu.Lock()
	defer g.mu.Unlock()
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
		name, err := p.Name()
		if err != nil || name == "" {
			continue // 权限受限或已退出进程跳过
		}
		cpu, _ := cp.Percent(0) // 瞬时百分比：与保留对象上一次样本的差值
		mem, _ := p.MemoryInfo()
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

func (g *gopsutilCollector) KillProcess(pid int) error {
	found, err := process.PidExists(int32(pid))
	if err != nil {
		return err
	}
	if !found {
		return errProcNotFound
	}
	return killProcessOS(pid)
}

func (g *gopsutilCollector) SystemInfo() (SysInfo, error) {
	hi, err := host.Info()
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
		la, err := load.Avg()
		if err == nil {
			si.LoadAvg = []float64{la.Load1, la.Load5, la.Load15}
		}
	}
	return si, nil
}
