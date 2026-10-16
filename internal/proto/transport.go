package proto

import (
	"io"
	"sync"
)

// Transport 是消息式传输：一次 Send/Recv 对应一条 WebSocket 消息。
// 真实实现是 WebSocket 适配器（P1 引入）；测试与 benchmark 用 PipePair。
//
// 缓冲所有权（P1 WebSocket 适配器作者依赖此契约）：
//   - Recv 返回的字节归调用方所有，实现不得复用该缓冲——Decode 会别名引用 payload；
//   - Send 相反：实现不得保留 b（proto 层会复用缓冲）。
type Transport interface {
	// Send 发送一帧字节。实现不得保留 b（proto 层会复用缓冲）。
	Send(b []byte) error
	// Recv 阻塞接收一帧字节；连接关闭后返回 io.EOF。
	// 已入队消息先于 EOF 交付（排空优先，与 WebSocket 交付语义一致）。
	Recv() ([]byte, error)
	Close() error
}

const pipeBuffer = 256

// PipePair 返回一对互通的内存 Transport。仅用于测试。
func PipePair() (Transport, Transport) {
	ab := make(chan []byte, pipeBuffer)
	ba := make(chan []byte, pipeBuffer)
	done := make(chan struct{})
	var once sync.Once
	closeFn := func() { once.Do(func() { close(done) }) }
	return &pipeTransport{send: ab, recv: ba, done: done, closeFn: closeFn},
		&pipeTransport{send: ba, recv: ab, done: done, closeFn: closeFn}
}

type pipeTransport struct {
	send    chan<- []byte
	recv    <-chan []byte
	done    chan struct{}
	closeFn func()
}

func (p *pipeTransport) Send(b []byte) error {
	cp := make([]byte, len(b)) // 不保留调用方缓冲
	copy(cp, b)
	// 先做非阻塞关闭检查：Go select 在两 case 同就绪时均匀随机，
	// 若不预检，缓冲有空位时关闭后的 Send 会 50% 概率成功。
	select {
	case <-p.done:
		return io.ErrClosedPipe
	default:
	}
	select {
	case p.send <- cp:
		return nil
	case <-p.done:
		return io.ErrClosedPipe
	}
}

func (p *pipeTransport) Recv() ([]byte, error) {
	// 排空优先：已入队消息先于 EOF 送达（与 WebSocket 交付语义一致）。
	// 同理规避双就绪随机——否则关闭后缓冲里的消息会被 50% 概率丢弃。
	select {
	case b := <-p.recv:
		return b, nil
	default:
	}
	select {
	case b := <-p.recv:
		return b, nil
	case <-p.done:
		return nil, io.EOF
	}
}

func (p *pipeTransport) Close() error {
	p.closeFn()
	return nil
}
