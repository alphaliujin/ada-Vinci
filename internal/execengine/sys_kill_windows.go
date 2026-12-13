//go:build windows

package execengine

import (
	"errors"

	"golang.org/x/sys/windows"
)

// killProcessOS 单 PID 终止（非进程树）：OpenProcess + TerminateProcess。
func killProcessOS(pid int) error {
	h, err := windows.OpenProcess(windows.PROCESS_TERMINATE, false, uint32(pid))
	if err != nil {
		if errors.Is(err, windows.ERROR_INVALID_PARAMETER) {
			return errProcNotFound
		}
		return err
	}
	defer windows.CloseHandle(h)
	return windows.TerminateProcess(h, 1)
}
