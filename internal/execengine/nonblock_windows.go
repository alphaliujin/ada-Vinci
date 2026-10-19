//go:build windows

package execengine

// Windows 无 FIFO 语义（命名管道走独立路径，Stat 阶段已拒绝）。
const nonblockFlag = 0
