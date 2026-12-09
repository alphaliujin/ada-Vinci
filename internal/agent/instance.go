package agent

import (
	"errors"
	"os"
)

// ErrAlreadyRunning 另一个 agent 实例已持有同一把实例锁。
var ErrAlreadyRunning = errors.New("agent: 另一个 agent 实例正在运行")

// InstanceLock 进程级单实例锁：用文件锁实现，进程退出（含崩溃）时由内核释放，
// 不会留下需要人工清理的陈旧锁。锁文件本身不删除，避免「删除旧锁文件 +
// 重建」之间的竞争让两个进程各持一个 inode 的锁。
type InstanceLock struct{ f *os.File }

// AcquireInstanceLock 非阻塞地获取 path 上的独占锁。
// 已被占用返回 ErrAlreadyRunning；其它错误（如目录只读）原样返回，调用方
// 可告警后继续启动——单实例保护不应让 agent 完全无法运行。
func AcquireInstanceLock(path string) (*InstanceLock, error) {
	f, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}
	ok, err := tryLockFile(f)
	if err != nil {
		f.Close()
		return nil, err
	}
	if !ok {
		f.Close()
		return nil, ErrAlreadyRunning
	}
	return &InstanceLock{f: f}, nil
}

// Release 释放锁；nil 接收者安全（启动失败路径可直接 defer）。
func (l *InstanceLock) Release() error {
	if l == nil || l.f == nil {
		return nil
	}
	unlockFile(l.f)
	err := l.f.Close()
	l.f = nil
	return err
}
