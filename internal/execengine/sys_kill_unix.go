//go:build unix

package execengine

import (
	"errors"
	"syscall"
)

// killProcessOS 单 PID 终止（非进程树）：SIGKILL。
func killProcessOS(pid int) error {
	if err := syscall.Kill(pid, syscall.SIGKILL); err != nil {
		if errors.Is(err, syscall.ESRCH) {
			return errProcNotFound
		}
		return err
	}
	return nil
}
