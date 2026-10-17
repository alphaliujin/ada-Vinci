//go:build unix

package execengine

import "syscall"

// killProcessOS 单 PID 终止（非进程树）：SIGKILL。
func killProcessOS(pid int) error {
	return syscall.Kill(pid, syscall.SIGKILL)
}
