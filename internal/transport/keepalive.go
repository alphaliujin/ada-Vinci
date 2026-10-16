package transport

import (
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
)

// Keepalive 心跳循环：每轮 Ping(timeout)，成功后回调 onAlive（可为 nil，
// relay 用于刷新仪表盘的「最后心跳」），再等待 interval 进入下一轮；
// 任一轮超时或会话终止即返回（超时返回 proto.ErrPingTimeout）。
//
// 调用方语义：返回非 nil 错误意味着对端在 interval+timeout 内无任何 PONG
// ——应关闭会话。默认 30s/60s 时最坏检测 = 90s，符合 protocol.md §4。
// 本函数在调用方 goroutine 中运行（约定：go func(){ ... }()）。
func Keepalive(s *proto.Session, interval, timeout time.Duration, onAlive func()) error {
	for {
		if err := s.Ping(timeout); err != nil {
			return err
		}
		select {
		case <-s.Done():
			return s.Err()
		default:
		}
		if onAlive != nil {
			onAlive()
		}
		select {
		case <-time.After(interval):
		case <-s.Done():
			return s.Err()
		}
	}
}
