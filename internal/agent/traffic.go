package agent

import (
	"context"
	"net/http"
	"sync"

	"github.com/alpha/ada-vinci/internal/proto"
)

// trafficStats 会话累计收发字节数。独立互斥锁：与 Agent.mu 分离，
// 传输层热路径（每帧计数）不占用状态锁。
type trafficStats struct {
	mu  sync.Mutex
	in  int64
	out int64
}

func (s *trafficStats) addIn(n int) {
	s.mu.Lock()
	s.in += int64(n)
	s.mu.Unlock()
}

func (s *trafficStats) addOut(n int) {
	s.mu.Lock()
	s.out += int64(n)
	s.mu.Unlock()
}

func (s *trafficStats) snapshot() (in, out int64) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.in, s.out
}

// countingTransport 传输层计字节：Send 成功才计发送；Recv 只要有负载就计接收
// （即使同时返回错误——关闭时最后一帧已交付）。
type countingTransport struct {
	inner proto.Transport
	stats *trafficStats
}

func (t *countingTransport) Send(b []byte) error {
	if err := t.inner.Send(b); err != nil {
		return err
	}
	t.stats.addOut(len(b))
	return nil
}

func (t *countingTransport) Recv() ([]byte, error) {
	b, err := t.inner.Recv()
	if len(b) > 0 {
		t.stats.addIn(len(b))
	}
	return b, err
}

func (t *countingTransport) Close() error { return t.inner.Close() }

// countingDialer 拨号成功后包装计数层；base 为 nil 时使用生产拨号。
func countingDialer(base Dialer, stats *trafficStats) Dialer {
	if base == nil {
		base = defaultDialer
	}
	return func(ctx context.Context, url string, header http.Header) (proto.Transport, error) {
		tr, err := base(ctx, url, header)
		if err != nil {
			return nil, err
		}
		return &countingTransport{inner: tr, stats: stats}, nil
	}
}
