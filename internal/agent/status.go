package agent

import (
	"strings"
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

// LogLevel 日志级别：Info 在展示时不带标签，Warn/Error 带标签。
type LogLevel int

const (
	LogInfo LogLevel = iota
	LogWarn
	LogError
)

// LogEntry 一条结构化日志：入队时刻 + 级别 + 文本。
type LogEntry struct {
	Time  time.Time
	Level LogLevel
	Text  string
}

// LogQueue 非阻塞日志队列：消费者慢则丢最旧，永不反压生产者。
type LogQueue struct {
	mu    sync.Mutex
	buf   []LogEntry
	capFn int
}

func NewLogQueue(capacity int) *LogQueue {
	return &LogQueue{buf: make([]LogEntry, 0, capacity), capFn: capacity}
}

// Push Info 级别快捷方式。
func (q *LogQueue) Push(text string) { q.PushLevel(LogInfo, text) }

// sanitizeLogText 清理外部输入（relay 下发的 dialAddr、网络错误等）进入日志/
// LastError 的文本：换行与控制字符替换为空格，限制最长 2048 字符，避免日志
// 注入与单条超大文本撑爆 UI 缓冲。
func sanitizeLogText(s string) string {
	s = strings.Map(func(r rune) rune {
		if r == '\n' || r == '\r' || r == '\t' {
			return ' '
		}
		if r < 0x20 || r == 0x7f || (r >= 0x80 && r <= 0x9f) || r == '\u2028' || r == '\u2029' {
			return ' '
		}
		return r
	}, s)
	runes := []rune(s)
	if len(runes) > 2048 {
		s = string(runes[:2048]) + "…"
	}
	return s
}

// PushLevel 以指定级别入队，入队时刻即打时间戳（与消费时刻无关）。
func (q *LogQueue) PushLevel(level LogLevel, text string) {
	e := LogEntry{Time: time.Now(), Level: level, Text: sanitizeLogText(text)}
	q.mu.Lock()
	defer q.mu.Unlock()
	if len(q.buf) >= q.capFn {
		copy(q.buf, q.buf[1:])
		q.buf[len(q.buf)-1] = e
		return
	}
	q.buf = append(q.buf, e)
}

func (q *LogQueue) DrainAll() []LogEntry {
	q.mu.Lock()
	defer q.mu.Unlock()
	if len(q.buf) == 0 {
		// UI 每 250ms 空轮询一次：不分配，避免无意义的 GC 压力。
		return nil
	}
	out := q.buf
	q.buf = make([]LogEntry, 0, q.capFn)
	return out
}
