package agent

import (
	"sync"
	"time"
)

// RelayState 中转连接状态（UI 两状态之一）。
type RelayState int

const (
	StateConnecting RelayState = iota
	StateConnected
	StateReconnecting
	StateStopped
)

func (s RelayState) String() string {
	switch s {
	case StateConnected:
		return "已连接"
	case StateReconnecting:
		return "重连中"
	case StateStopped:
		return "已停止"
	default:
		return "连接中"
	}
}

// Status UI 快照：中转连接状态 + 重连倒计时 + 本地接入台数 + 流量统计 +
// 最近非致命错误 + 致命错误。
type Status struct {
	State         RelayState
	RetryIn       time.Duration // StateReconnecting 时的剩余等待
	AttachedCount int
	BytesIn       int64  // 累计接收字节（传输层负载）
	BytesOut      int64  // 累计发送字节（传输层负载）
	LastError     string // 最近非致命错误（连接失败/会话断开），连上后清空；致命错误见 FatalErr
	FatalErr      string
}

// LogQueue 非阻塞日志队列：消费者慢则丢最旧，永不反压生产者。
type LogQueue struct {
	mu    sync.Mutex
	buf   []string
	capFn int
}

func NewLogQueue(capacity int) *LogQueue {
	return &LogQueue{buf: make([]string, 0, capacity), capFn: capacity}
}

func (q *LogQueue) Push(line string) {
	q.mu.Lock()
	defer q.mu.Unlock()
	if len(q.buf) >= q.capFn {
		copy(q.buf, q.buf[1:])
		q.buf[len(q.buf)-1] = line
		return
	}
	q.buf = append(q.buf, line)
}

func (q *LogQueue) DrainAll() []string {
	q.mu.Lock()
	defer q.mu.Unlock()
	if len(q.buf) == 0 {
		// UI 每 250ms 空轮询一次：不分配，避免无意义的 GC 压力。
		return nil
	}
	out := q.buf
	q.buf = make([]string, 0, q.capFn)
	return out
}
