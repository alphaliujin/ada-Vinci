package proto

import (
	crand "crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"sync"
	"time"
)

var (
	ErrNotInitiator = errors.New("proto: 仅发起方可 OpenChannel")
	ErrTransport    = errors.New("proto: 传输层错误")
	ErrIDExhausted  = errors.New("proto: 通道 ID 耗尽")
	ErrProtocol     = errors.New("proto: 协议错误")
	ErrFlowControl  = errors.New("proto: 对端超出流控预算")
	ErrPingTimeout  = errors.New("proto: PING 超时")
)

// Role 连接角色：谁发起 OPEN 谁分配 ID（protocol.md §6.1）。
type Role int

const (
	RoleInitiator Role = iota // 本端发起通道（client 连接 / relay→agent 侧）
	RoleAcceptor              // 本端接受通道（relay←client 侧 / agent）
)

// Handler 处理对端发来的通道。
type Handler interface {
	Accept(ch *Channel, openPayload []byte) error
}

type HandlerFunc func(ch *Channel, openPayload []byte) error

func (f HandlerFunc) Accept(ch *Channel, open []byte) error { return f(ch, open) }

// Session 一条连接上的多路复用会话。NewSession 即启动读循环。
type Session struct {
	t       Transport
	role    Role
	handler Handler

	mu     sync.Mutex
	chans  map[uint32]*Channel
	nextID uint32

	sendMu sync.Mutex // 串行化出帧，避免交错

	events chan []byte
	pingCh chan struct{}

	done      chan struct{}
	closeOnce sync.Once
	err       error
}

func NewSession(t Transport, role Role, h Handler) *Session {
	s := &Session{
		t:       t,
		role:    role,
		handler: h,
		chans:   make(map[uint32]*Channel),
		events:  make(chan []byte, 64),
		pingCh:  make(chan struct{}, 1),
		done:    make(chan struct{}),
	}
	go s.readLoop()
	return s
}

// OpenChannel 发起通道。payload 为 OPEN 帧的 JSON 描述。
func (s *Session) OpenChannel(openPayload []byte) (*Channel, error) {
	if s.role != RoleInitiator {
		return nil, ErrNotInitiator
	}
	s.mu.Lock()
	if s.nextID >= 1<<31-1 {
		s.mu.Unlock()
		return nil, ErrIDExhausted
	}
	s.nextID++
	id := s.nextID
	ch := newChannel(id, s)
	s.chans[id] = ch
	s.mu.Unlock()
	if err := s.sendFrame(Frame{Kind: KindOpen, Channel: id, Payload: openPayload}); err != nil {
		return nil, err
	}
	return ch, nil
}

// Events 返回控制事件（channel 0 EVENT payload）流。
func (s *Session) Events() <-chan []byte { return s.events }

// SendEvent 在 channel 0 发送控制事件。
func (s *Session) SendEvent(payload []byte) error {
	return s.sendFrame(Frame{Kind: KindEvent, Payload: payload})
}

// Ping 发应用层心跳并等待 PONG。nonce 用 crypto/rand 生成（防预测）。
func (s *Session) Ping(timeout time.Duration) error {
	nonce := make([]byte, 8)
	if _, err := crand.Read(nonce); err != nil {
		return fmt.Errorf("proto: 生成 PING nonce 失败: %w", err)
	}
	if err := s.sendFrame(Frame{Kind: KindPing, Payload: nonce}); err != nil {
		return err
	}
	select {
	case <-s.pingCh:
		return nil
	case <-time.After(timeout):
		return ErrPingTimeout
	case <-s.done:
		return s.Err()
	}
}

// Done 会话终止（传输错误或 Close）后关闭。
func (s *Session) Done() <-chan struct{} { return s.done }

// Err 会话终止原因；主动 Close 时为 nil。
func (s *Session) Err() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.err
}

// Close 主动关闭会话与传输。
func (s *Session) Close() error {
	s.fatal(nil)
	return nil
}

func (s *Session) sendFrame(f Frame) error {
	// §3 发送方义务：超限载荷不得上线（对端 Decode 会直接杀会话），本地拒绝。
	if len(f.Payload) > MaxPayload {
		return ErrTooLarge
	}
	s.sendMu.Lock()
	defer s.sendMu.Unlock()
	if err := s.t.Send(f.Encode()); err != nil {
		s.fatal(err)
		return err
	}
	return nil
}

func (s *Session) readLoop() {
	for {
		b, err := s.t.Recv()
		if err != nil {
			if err != io.EOF {
				err = errors.Join(ErrTransport, err)
			}
			s.fatal(err)
			return
		}
		f, err := Decode(b)
		if err != nil {
			s.fatal(err)
			return
		}
		if err := s.route(f); err != nil {
			s.fatal(err)
			return
		}
	}
}

func (s *Session) route(f Frame) error {
	switch f.Kind {
	case KindOpen:
		if s.role != RoleAcceptor || f.Channel == 0 {
			return ErrProtocol
		}
		s.mu.Lock()
		if _, dup := s.chans[f.Channel]; dup {
			s.mu.Unlock()
			return ErrProtocol // 重复 ID
		}
		ch := newChannel(f.Channel, s)
		s.chans[f.Channel] = ch
		s.mu.Unlock()
		if s.handler == nil {
			// 无 handler：与 handler 返回错误同型——回 CLOSE(0x0003) 并移除通道，
			// 否则发起方写满信用后永久阻塞（无人 Read 也无人 CLOSE）。
			ch.closeWith(CloseRejected, true)
			if ch.closeRecv(CloseRejected) { // closeWith 已标记 sentCls → 双向关闭
				s.removeChan(f.Channel)
			}
			return nil
		}
		go func(ch *Channel, payload []byte) {
			if err := s.handler.Accept(ch, payload); err != nil {
				ch.closeWith(CloseRejected, true)
				if ch.closeRecv(CloseRejected) { // 让本端 Read 立即出错而非悬挂
					s.removeChan(ch.ID())
				}
			}
		}(ch, f.Payload)
		return nil

	case KindData:
		if f.Channel == 0 {
			return ErrProtocol
		}
		ch := s.lookupChan(f.Channel)
		if ch == nil {
			return nil // 迟到数据，容忍（protocol.md §6.3）
		}
		return ch.deliver(f.Payload)

	case KindWindow:
		if len(f.Payload) != 4 {
			return ErrProtocol
		}
		if ch := s.lookupChan(f.Channel); ch != nil {
			ch.addCredit(int64(binary.BigEndian.Uint32(f.Payload)))
		}
		return nil

	case KindClose:
		if len(f.Payload) != 2 {
			return ErrProtocol
		}
		ch := s.lookupChan(f.Channel)
		if ch == nil {
			return nil
		}
		// 仅当本端此前已发 CLOSE（双向关闭）才移除；半关闭下通道须保留到
		// 本端 CLOSE 发出为止，否则对端读后归还的 WINDOW 会被丢弃，本端
		// 写者停在初始窗口（详见 closeRecv 注释）。
		if ch.closeRecv(binary.BigEndian.Uint16(f.Payload)) {
			s.removeChan(f.Channel)
		}
		return nil

	case KindPing:
		if f.Channel != 0 {
			return ErrProtocol // §6.3：非 0 通道上的 PING → 协议错误断开
		}
		// §4：收到 PING 与收到 PONG 一样都是存活信号；先记账再回 PONG。
		select {
		case s.pingCh <- struct{}{}:
		default:
		}
		return s.sendFrame(Frame{Kind: KindPong, Payload: f.Payload})

	case KindPong:
		if f.Channel != 0 {
			return nil
		}
		select {
		case s.pingCh <- struct{}{}:
		default:
		}
		return nil

	case KindEvent:
		if f.Channel != 0 {
			return ErrProtocol
		}
		select {
		case s.events <- f.Payload:
		case <-s.done:
		}
		return nil
	}
	return ErrProtocol
}

func (s *Session) lookupChan(id uint32) *Channel {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.chans[id]
}

func (s *Session) removeChan(id uint32) {
	s.mu.Lock()
	delete(s.chans, id)
	s.mu.Unlock()
}

// fatal 终止会话：记录原因、关传输、唤醒所有通道等待者。err=nil 表示主动关闭。
func (s *Session) fatal(err error) {
	s.closeOnce.Do(func() {
		s.mu.Lock()
		s.err = err
		chans := make([]*Channel, 0, len(s.chans))
		for _, ch := range s.chans {
			chans = append(chans, ch)
		}
		s.mu.Unlock()
		for _, ch := range chans {
			ch.kill()
		}
		close(s.done)
		s.t.Close()
	})
}
