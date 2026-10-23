package proto

import (
	"encoding/binary"
	"fmt"
	"io"
	"sync"
)

// InitialWindow 每通道每方向初始流控信用（protocol.md §7）。
const InitialWindow = 256 << 10

// CloseError 非 NORMAL 原因的通道关闭，读取端以错误结束。
type CloseError struct{ Reason uint16 }

func (e *CloseError) Error() string {
	return fmt.Sprintf("proto: 通道被关闭，原因码 0x%04x", e.Reason)
}

// Channel 一条多路复用逻辑通道，实现 io.ReadWriteCloser。
type Channel struct {
	id   uint32
	sess *Session

	mu       sync.Mutex
	cond     *sync.Cond // 信用/缓冲/关闭任一状态变化都广播
	sendCred int64      // 剩余发送预算（字节）
	recvCred int64      // 对端未归还的接收预算（超收即协议错误）
	rbuf     []byte     // 已收未读
	readEOF  bool       // 已收 CLOSE，排空后 Read → EOF
	recvRsn  uint16     // 对端 CLOSE 的原因码
	sentCls  bool       // 本端已发 CLOSE（半关闭）
	dead     bool       // 会话级故障
}

func newChannel(id uint32, sess *Session) *Channel {
	c := &Channel{id: id, sess: sess, sendCred: InitialWindow, recvCred: InitialWindow}
	c.cond = sync.NewCond(&c.mu)
	return c
}

// ID 返回本连接上分配的通道 ID。
func (c *Channel) ID() uint32 { return c.id }

// Write 写入 p：按 MaxPayload 分帧、按剩余信用切片，信用为 0 时阻塞。
func (c *Channel) Write(p []byte) (int, error) {
	total := 0
	for len(p) > 0 {
		n, err := c.waitCredit(len(p))
		if err != nil {
			return total, err
		}
		// 无需预拷贝：sendFrame 同步执行 Encode（独立分配）并经 sendMu
		// 串行发送；两个 Transport 实现均不保留入参（WS 契约见 ws.go，
		// pipeTransport.Send 自行拷贝）。
		if err := c.sess.sendFrame(Frame{Kind: KindData, Channel: c.id, Payload: p[:n]}); err != nil {
			return total, err
		}
		p = p[n:]
		total += n
	}
	return total, nil
}

// waitCredit 预支最多 min(want, 剩余, MaxPayload) 字节预算。
func (c *Channel) waitCredit(want int) (int, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	for c.sendCred <= 0 && !c.dead && !c.sentCls {
		c.cond.Wait()
	}
	if c.dead || c.sentCls {
		return 0, io.ErrClosedPipe
	}
	n := int64(want)
	if n > c.sendCred {
		n = c.sendCred
	}
	if n > MaxPayload {
		n = MaxPayload
	}
	c.sendCred -= n
	return int(n), nil
}

// Read 读取对端数据；缓冲空且已收 CLOSE → EOF（非 NORMAL 原因则返回 CloseError）。
func (c *Channel) Read(p []byte) (int, error) {
	c.mu.Lock()
	for len(c.rbuf) == 0 && !c.readEOF && !c.dead {
		c.cond.Wait()
	}
	if len(c.rbuf) == 0 {
		rsn := c.recvRsn
		c.mu.Unlock()
		if rsn != CloseNormal {
			return 0, &CloseError{Reason: rsn}
		}
		return 0, io.EOF
	}
	n := copy(p, c.rbuf)
	c.rbuf = c.rbuf[n:]
	c.recvCred += int64(n) // 消费即恢复接收预算
	c.mu.Unlock()
	if n > 0 {
		c.returnWindow(n)
	}
	return n, nil
}

func (c *Channel) returnWindow(n int) {
	var b [4]byte
	binary.BigEndian.PutUint32(b[:], uint32(n))
	_ = c.sess.sendFrame(Frame{Kind: KindWindow, Channel: c.id, Payload: b[:]})
}

// Close 半关闭：发送 CLOSE(NORMAL)，本端不再写；仍可继续 Read 排空。
func (c *Channel) Close() error { return c.closeWith(CloseNormal, true) }

// CloseReason 以指定原因码半关闭：发送 CLOSE(reason)，本端不再写，仍可 Read 排空。
// 导出的异常关闭出口：中继桥接 0x0001/0x0004、agent 报 0x0006（§9）。
func (c *Channel) CloseReason(reason uint16) error { return c.closeWith(reason, true) }

func (c *Channel) closeWith(reason uint16, markSent bool) error {
	c.mu.Lock()
	if c.sentCls {
		c.mu.Unlock()
		return nil
	}
	var bothClosed bool
	if markSent {
		c.sentCls = true
		bothClosed = c.readEOF // 双向均已 CLOSE：发帧后通道可移出会话
		// 必须广播：waitCredit 的等待条件含 !sentCls，缺此广播则
		// 信用耗尽的写者永不被唤醒（对端停止读取时永久挂起）。
		c.cond.Broadcast()
	}
	c.mu.Unlock()
	var b [2]byte
	binary.BigEndian.PutUint16(b[:], reason)
	err := c.sess.sendFrame(Frame{Kind: KindClose, Channel: c.id, Payload: b[:]})
	if bothClosed {
		c.sess.removeChan(c.id)
	}
	return err
}

// ---- 以下由 Session 读循环调用 ----

// deliver 投递一帧 DATA。超收（超出未归还预算）返回 ErrFlowControl。
func (c *Channel) deliver(p []byte) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.readEOF {
		// 对端 CLOSE 之后迟到的 DATA：protocol.md §6.3 要求静默忽略。
		// 不得追加进 rbuf（否则 EOF 之后仍能读出数据），也不可升级为
		// 协议错误（CLOSE 与 DATA 在途交错属正常竞态）。
		return nil
	}
	if c.recvCred < int64(len(p)) {
		return ErrFlowControl
	}
	c.recvCred -= int64(len(p))
	c.rbuf = append(c.rbuf, p...)
	c.cond.Broadcast()
	return nil
}

func (c *Channel) addCredit(n int64) {
	c.mu.Lock()
	c.sendCred += n
	c.cond.Broadcast()
	c.mu.Unlock()
}

// closeRecv 对端发来 CLOSE；返回本端此前是否已发过 CLOSE。
// 返回 true 表示双向均已关闭，调用方可移除通道；false 表示仅收到单向关闭，
// 通道必须继续留在会话表中。半关闭纪律（protocol.md §6.3）下本端仍可写：
// 对端在途数据仍由本端读取，本端反过来写出的数据要靠对端读后归还的 WINDOW
// 续命；此时移除通道会把后续 WINDOW 当作迟到帧丢弃，写者耗尽初始窗口
// （256 KiB）后永久阻塞，反向流量停摆。
func (c *Channel) closeRecv(reason uint16) bool {
	c.mu.Lock()
	c.readEOF = true
	c.recvRsn = reason
	sent := c.sentCls
	c.cond.Broadcast()
	c.mu.Unlock()
	return sent
}

// kill 会话级故障：唤醒所有阻塞的读写者。
func (c *Channel) kill() {
	c.mu.Lock()
	c.dead = true
	c.cond.Broadcast()
	c.mu.Unlock()
}
