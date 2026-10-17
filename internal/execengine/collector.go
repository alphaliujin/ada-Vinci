package execengine

// SysCollector 进程/系统信息采集抽象；真实实现 gopsutil（Task 12），测试注入假采集器。
type SysCollector interface {
	ListProcesses() ([]ProcessInfo, error)
	KillProcess(pid int) error
	SystemInfo() (SysInfo, error)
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
