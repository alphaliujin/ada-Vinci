//go:build unix

package execengine

import "syscall"

// nonblockFlag 让 open(FIFO) 不阻塞：先拿到 fd 再做 fstat 拒绝非普通文件。
const nonblockFlag = syscall.O_NONBLOCK
