//go:build unix

package agent

import (
	"errors"
	"os"
	"syscall"
)

// tryLockFile 以 flock LOCK_EX|LOCK_NB 尝试加锁；已被占用返回 (false, nil)。
func tryLockFile(f *os.File) (bool, error) {
	err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
	switch {
	case err == nil:
		return true, nil
	case errors.Is(err, syscall.EWOULDBLOCK):
		return false, nil
	default:
		return false, err
	}
}

func unlockFile(f *os.File) {
	_ = syscall.Flock(int(f.Fd()), syscall.LOCK_UN)
}
