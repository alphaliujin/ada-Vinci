//go:build windows

package agent

import (
	"os"

	"golang.org/x/sys/windows"
)

// tryLockFile 以 LockFileEx 非阻塞独占锁定一个字节；已被占用返回 (false, nil)。
func tryLockFile(f *os.File) (bool, error) {
	var overlapped windows.Overlapped
	err := windows.LockFileEx(
		windows.Handle(f.Fd()),
		windows.LOCKFILE_EXCLUSIVE_LOCK|windows.LOCKFILE_FAIL_IMMEDIATELY,
		0, 1, 0, &overlapped)
	switch {
	case err == nil:
		return true, nil
	case err == windows.ERROR_LOCK_VIOLATION:
		return false, nil
	default:
		return false, err
	}
}

func unlockFile(f *os.File) {
	var overlapped windows.Overlapped
	_ = windows.UnlockFileEx(windows.Handle(f.Fd()), 0, 1, 0, &overlapped)
}
