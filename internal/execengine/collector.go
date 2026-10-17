package execengine

import "context"

// SysCollector 进程/系统信息采集抽象；真实实现 gopsutil（Task 12），测试注入假采集器。
// 方法必须接收 ctx：采集可能阻塞（NFS/权限/驱动异常），而引擎只有单个串行
// worker——取消必须能传到采集层，否则一个 ps/sys 调用就能卡死整条通道。
type SysCollector interface {
	ListProcesses(ctx context.Context) ([]ProcessInfo, error)
	KillProcess(ctx context.Context, pid int) error
	SystemInfo(ctx context.Context) (SysInfo, error)
}

// ProcessInfo 单个进程摘要（ps 工具用）。
type ProcessInfo struct {
	PID      int     `json:"pid"`
	Name     string  `json:"name"`
	CPU      float64 `json:"cpu"`
	MemBytes int64   `json:"memBytes"`
}

// SysInfo 系统摘要（sys 工具用）。
type SysInfo struct {
	OS        string    `json:"os"`
	Arch      string    `json:"arch"`
	Hostname  string    `json:"hostname"`
	LoadAvg   []float64 `json:"loadAvg"` // Windows 为 null
	UptimeSec uint64    `json:"uptimeSec"`
}
