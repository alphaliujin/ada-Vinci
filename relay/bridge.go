package main

import (
	"errors"
	"io"
	"sync"

	"github.com/alpha/ada-vinci/internal/proto"
)

// agentConnHandler agent 连接入站 OPEN 的严格门禁：§6.1 规定 agent 连接上
// 只有 relay 发起 OPEN，注册前或注册后的入站 OPEN 都是协议错误，整条会话关闭
// （注册前同时违反 §5「注册前收到其他帧 → 协议错误断开」）。
func (s *Server) agentConnHandler(cs *connState) proto.HandlerFunc {
	return func(_ *proto.Channel, _ []byte) error {
		cs.closeSess()
		return errAgentOpen
	}
}

// clientConnHandler client 连接入站 OPEN 的完整处理：
// 注册门禁（§5）→ 连接级通道限流 → 解析 OPEN → 查机器 → 在 agent 会话上开通道 →
// attach → 双向泵（阻塞至终结）→ detach。
func (s *Server) clientConnHandler(cs *connState) proto.HandlerFunc {
	return func(ch *proto.Channel, open []byte) error {
		if !cs.registered.Load() {
			// §5 严格门禁：注册前的 OPEN 视为协议错误，整条会话关闭
			cs.closeSess()
			return errNotRegistered
		}
		if n := cs.entry.channels.Add(1); n > int64(s.cfg.Limits.MaxChannelsPerConn) {
			cs.entry.channels.Add(-1)
			// 先发 OVERLOADED 再返回错误：底库对已发 CLOSE 的通道不再补发 REJECTED，
			// 客户端收到的原因码恰为 0x0004（Task 7 有钉子测试）。
			ch.CloseReason(proto.CloseOverloaded)
			return errChannelLimit
		}
		defer cs.entry.channels.Add(-1)

		op, err := proto.ParseOpenPayload(open)
		if err != nil {
			ch.CloseReason(proto.CloseRejected)
			return err
		}
		m := s.reg.Machine(op.Target)
		if m == nil {
			ch.CloseReason(proto.CloseUnknownMachine)
			return errUnknownMachine
		}
		if s.cfg.Access.MachineVisibility != machineVisibilityAll {
			if _, ok := cs.entry.machineTokens[m.tokenHash]; !ok {
				ch.CloseReason(proto.CloseUnknownMachine)
				return errUnknownMachine
			}
		}
		// 单机/全局限额：多客户端可向同一 agent 叠加通道，必须在桥接前限制。
		if n := m.channels.Add(1); s.cfg.Limits.MaxChannelsPerAgent > 0 &&
			n > int64(s.cfg.Limits.MaxChannelsPerAgent) {
			m.channels.Add(-1)
			ch.CloseReason(proto.CloseOverloaded)
			return errAgentChannels
		}
		defer m.channels.Add(-1)
		if n := s.totalChannels.Add(1); s.cfg.Limits.MaxChannelsTotal > 0 &&
			n > int64(s.cfg.Limits.MaxChannelsTotal) {
			s.totalChannels.Add(-1)
			ch.CloseReason(proto.CloseOverloaded)
			return errGlobalChannels
		}
		defer s.totalChannels.Add(-1)

		agentCh, err := m.sess.OpenChannel(op.ForwardedJSON())
		if err != nil {
			// agent 会话刚死：对 client 等价于机器离线
			ch.CloseReason(proto.CloseUnknownMachine)
			return err
		}

		if m.attach(cs.entry.id) {
			s.sendEvent(m.sess, proto.AttachEvent{Type: "attach", Client: cs.entry.id, Channels: 1})
			s.notifyState()
		}
		defer func() {
			if m.detach(cs.entry.id) {
				s.sendEvent(m.sess, proto.DetachEvent{Type: "detach", Client: cs.entry.id})
				s.notifyState()
			}
		}()

		s.bridge(ch, agentCh, cs, m)
		return nil
	}
}

// bridge 双向搬运直到两个方向都终结。语义表见计划文档；
// 关键点：每个方向终结时负责通知 dst 对端（CLOSE 或 CloseReason），
// 解链依赖 §6.3 半关闭纪律（对端收到 CLOSE 后回 CLOSE）。
func (s *Server) bridge(clientCh, agentCh *proto.Channel, cs *connState, m *machineEntry) {
	// 启动泵前经加锁访问器取一次会话指针，避免裸读 cs.sess 与连接建立写入竞争。
	clientSess := cs.session()
	var wg sync.WaitGroup
	wg.Add(2)
	go func() { defer wg.Done(); s.pump(clientCh, agentCh, clientSess, cs.entry, m, true) }()
	go func() { defer wg.Done(); s.pump(agentCh, clientCh, m.sess, cs.entry, m, false) }()
	wg.Wait()
}

// pump 单向泵（clientToAgent=true 时 src=clientCh、dst=agentCh）。
// 字节计数只记成功写给 dst 的量（写失败前的部分写计入）。
func (s *Server) pump(src, dst *proto.Channel, srcSess *proto.Session, ce *clientEntry, m *machineEntry, clientToAgent bool) {
	buf := make([]byte, proto.MaxPayload)
	for {
		n, rerr := src.Read(buf)
		if n > 0 {
			w, werr := dst.Write(buf[:n])
			if w > 0 {
				s.countBytes(ce, m, clientToAgent, w)
			}
			if werr != nil {
				// dst 会话已死：本方向终结，对侧泵负责通知自己的对端
				return
			}
		}
		if rerr == nil {
			continue
		}
		if rerr == io.EOF {
			if srcSess.Err() == nil {
				// 对端 CLOSE(NORMAL)：半关闭透传
				dst.Close()
				return
			}
			// 链路死亡（DEFER #2：与正常半关闭在此分岔）
			if clientToAgent {
				dst.Close() // client 消失：agent 侧 NORMAL（无人在听）
			} else {
				dst.CloseReason(proto.CloseUnknownMachine) // 机器死亡：client 必须看到 0x0001
			}
			return
		}
		var ceErr *proto.CloseError
		if errors.As(rerr, &ceErr) {
			dst.CloseReason(ceErr.Reason) // 对端带原因码关闭：原样转发
			return
		}
		// 其他读取错误（会话死亡与本端读取竞态）：按链路死亡处理
		if clientToAgent {
			dst.Close()
		} else {
			dst.CloseReason(proto.CloseUnknownMachine)
		}
		return
	}
}

func (s *Server) countBytes(ce *clientEntry, m *machineEntry, clientToAgent bool, n int) {
	if clientToAgent {
		m.bytesToAgent.Add(uint64(n))
		ce.bytesOut.Add(uint64(n))
	} else {
		m.bytesToClient.Add(uint64(n))
		ce.bytesIn.Add(uint64(n))
	}
}
