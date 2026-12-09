//go:build unix

package agent

import (
	"errors"
	"path/filepath"
	"testing"
)

// 单实例锁：第二个持有者必须拿到 ErrAlreadyRunning，释放后可重新获取。
func TestInstanceLockRejectsSecondHolder(t *testing.T) {
	path := filepath.Join(t.TempDir(), "agent.lock")
	first, err := AcquireInstanceLock(path)
	if err != nil {
		t.Fatalf("首次获取失败: %v", err)
	}
	if _, err := AcquireInstanceLock(path); !errors.Is(err, ErrAlreadyRunning) {
		t.Fatalf("第二次应返回 ErrAlreadyRunning，得到 %v", err)
	}
	first.Release()

	second, err := AcquireInstanceLock(path)
	if err != nil {
		t.Fatalf("释放后应可重新获取: %v", err)
	}
	second.Release()

	var nilLock *InstanceLock
	if err := nilLock.Release(); err != nil {
		t.Fatalf("nil 锁 Release 应为空操作: %v", err)
	}
}
