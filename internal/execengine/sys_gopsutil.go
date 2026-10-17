package execengine

import (
	"runtime"

	"github.com/shirou/gopsutil/v4/host"
	"github.com/shirou/gopsutil/v4/load"
	"github.com/shirou/gopsutil/v4/process"
)

// gopsutilCollector 生产采集器（gopsutil/v4，纯 Go 无 cgo）。
type gopsutilCollector struct{}

// realCollector 生产采集器；测试不替换 Options.Collector 时使用。
var realCollector SysCollector = gopsutilCollector{}

func (gopsutilCollector) ListProcesses() ([]ProcessInfo, error) {
	procs, err := process.Processes()
	if err != nil {
		return nil, err
	}
	out := make([]ProcessInfo, 0, len(procs))
	for _, p := range procs {
		name, err := p.Name()
		if err != nil || name == "" {
			continue // 权限受限或已退出进程跳过
		}
		cpu, _ := p.Percent(0) // 瞬时百分比（非阻塞采样）
		mem, _ := p.MemoryInfo()
		var rss int64
		if mem != nil {
			rss = int64(mem.RSS)
		}
		out = append(out, ProcessInfo{PID: int(p.Pid), Name: name, CPU: cpu, MemBytes: rss})
	}
	return out, nil
}

func (gopsutilCollector) KillProcess(pid int) error {
	found, _ := process.PidExists(int32(pid))
	if !found {
		return errProcNotFound
	}
	return killProcessOS(pid)
}

func (gopsutilCollector) SystemInfo() (SysInfo, error) {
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
