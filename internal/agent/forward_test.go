package agent

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"testing"
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
)

// echoServer 本地 TCP 回显服务。
func echoServer(t *testing.T) string {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				buf := make([]byte, 4096)
				for {
					n, err := c.Read(buf)
					if n > 0 {
						c.Write(buf[:n])
					}
					if err != nil {
						return
					}
				}
			}(c)
		}
	}()
	return ln.Addr().String()
}

// openChannelPair 建立两条互通 Session 并打开一条通道（发起侧视角）。
func openChannelPair(t *testing.T) (client *proto.Session, ch *proto.Channel, accepted chan *proto.Channel) {
	t.Helper()
	trA, trB := proto.PipePair()
	accepted = make(chan *proto.Channel, 1)
	agentSess := proto.NewSession(trB, proto.RoleAcceptor, proto.HandlerFunc(func(c *proto.Channel, open []byte) error {
		accepted <- c
		return nil
	}))
	t.Cleanup(func() { agentSess.Close() })
	client = proto.NewSession(trA, proto.RoleInitiator, nil)
	t.Cleanup(func() { client.Close() })
	var err error
	ch, err = client.OpenChannel([]byte(`{"type":"tcp-forward","dialAddr":"127.0.0.1:1"}`))
	if err != nil {
		t.Fatal(err)
	}
	return client, ch, accepted
}

// silentTCPServer 接受一条连接后保持沉默：从不写入，读到 FIN 后也不关闭连接。
// accepted 在连接被接受时收到该连接；sawEOF 在对端发来 FIN（读端 EOF）时收到通知。
func silentTCPServer(t *testing.T) (addr string, accepted <-chan net.Conn, sawEOF <-chan struct{}) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	acc := make(chan net.Conn, 1)
	eof := make(chan struct{}, 1)
	go func() {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		acc <- c
		buf := make([]byte, 1)
		if _, err := c.Read(buf); err != nil {
			eof <- struct{}{}
		}
		// 读到 FIN 后保持连接打开：不发送、不关闭。
	}()
	return ln.Addr().String(), acc, eof
}

// isHalfCloseEOF 半关闭链路各端可能报 io.EOF 或 CloseError(NORMAL)，二者都算正常收尾。
func isHalfCloseEOF(err error) bool {
	if err == io.EOF {
		return true
	}
	var ce *proto.CloseError
	return errors.As(err, &ce) && ce.Reason == proto.CloseNormal
}

func TestForwardRoundtrip(t *testing.T) {
	addr := echoServer(t)
	_, clientCh, accepted := openChannelPair(t)
	agentCh := <-accepted

	go Forward(context.Background(), agentCh, addr)

	clientCh.Write([]byte("ping"))
	// proto.Channel 无 deadline——用 goroutine+chan 读
	done := make(chan []byte, 1)
	go func() {
		b := make([]byte, 4)
		n, _ := clientCh.Read(b)
		done <- b[:n]
	}()
	select {
	case got := <-done:
		if string(got) != "ping" {
			t.Fatalf("got %q", got)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("回显超时")
	}
}

// recvFrameWithin 从原始传输读一帧并解码；3s 界限防回归挂起套件。
func recvFrameWithin(t *testing.T, tr proto.Transport) proto.Frame {
	t.Helper()
	type res struct {
		b   []byte
		err error
	}
	done := make(chan res, 1)
	go func() {
		b, err := tr.Recv()
		done <- res{b: b, err: err}
	}()
	select {
	case r := <-done:
		if r.err != nil {
			t.Fatalf("传输接收失败: %v", r.err)
		}
		f, err := proto.Decode(r.b)
		if err != nil {
			t.Fatalf("帧解码失败: %v", err)
		}
		return f
	case <-time.After(3 * time.Second):
		t.Fatal("等待帧超时（对端拒绝后未排水归还流控信用）")
		return proto.Frame{}
	}
}

// floodWithinCredit 以手工协议对端身份向 ch 发送 total 字节，严格按协议记账：
// 初始信用 256 KiB，用尽后只在收到 WINDOW 时继续。超出初始窗口的部分没有
// 真实排水就永远发不出去——这正是本回归要钉的行为。
//
// 用原始协议对端而非 proto.Session 的 Channel.Write：原始对端按线协议自行
// 记账，精确模拟 relay 桥接泵的线级行为，并让信用归还成为可显式断言的证据。
func floodWithinCredit(t *testing.T, tr proto.Transport, ch uint32, total int) {
	t.Helper()
	credit := int64(proto.InitialWindow)
	sent := 0
	buf := make([]byte, proto.MaxPayload)
	for sent < total {
		for credit <= 0 {
			f := recvFrameWithin(t, tr)
			if f.Kind != proto.KindWindow || f.Channel != ch || len(f.Payload) != 4 {
				t.Fatalf("等待 WINDOW 时收到 kind=0x%02x ch=%d payload=%d 字节",
					f.Kind, f.Channel, len(f.Payload))
			}
			credit += int64(binary.BigEndian.Uint32(f.Payload))
		}
		n := int64(total - sent)
		if n > credit {
			n = credit
		}
		if n > proto.MaxPayload {
			n = proto.MaxPayload
		}
		if err := tr.Send(proto.Frame{Kind: proto.KindData, Channel: ch, Payload: buf[:n]}.Encode()); err != nil {
			t.Fatalf("发送 DATA: %v", err)
		}
		credit -= n
		sent += int(n)
	}
}

// expectCloseRejectedFrame 读一帧并要求它是 CLOSE(0x0003)。
func expectCloseRejectedFrame(t *testing.T, tr proto.Transport, ch uint32) {
	t.Helper()
	f := recvFrameWithin(t, tr)
	if f.Kind != proto.KindClose || f.Channel != ch || len(f.Payload) != 2 {
		t.Fatalf("期待 CLOSE ch=%d，收到 kind=0x%02x ch=%d payload=%d 字节",
			ch, f.Kind, f.Channel, len(f.Payload))
	}
	if reason := binary.BigEndian.Uint16(f.Payload); reason != proto.CloseRejected {
		t.Fatalf("应 CloseRejected(0x0003)，收到 0x%04x", reason)
	}
}

// rawChannelPair 建立一条通道，发起侧返回原始传输（不建 proto.Session）。
// agent 侧会话随测试清理关闭。
func rawChannelPair(t *testing.T, openPayload string) (proto.Transport, *proto.Channel) {
	t.Helper()
	clientTr, agentTr := proto.PipePair()
	accepted := make(chan *proto.Channel, 1)
	agentSess := proto.NewSession(agentTr, proto.RoleAcceptor, proto.HandlerFunc(func(c *proto.Channel, open []byte) error {
		accepted <- c
		return nil
	}))
	t.Cleanup(func() { agentSess.Close() })
	if err := clientTr.Send(proto.Frame{Kind: proto.KindOpen, Channel: 1, Payload: []byte(openPayload)}.Encode()); err != nil {
		t.Fatalf("发送 OPEN: %v", err)
	}
	return clientTr, <-accepted
}

func TestForwardDialFailRejected(t *testing.T) {
	clientTr, agentCh := rawChannelPair(t, `{"type":"tcp-forward","dialAddr":"127.0.0.1:1"}`)
	go Forward(context.Background(), agentCh, "127.0.0.1:1") // 无监听，必然拒绝
	expectCloseRejectedFrame(t, clientTr, 1)

	// 回归：拒绝路径发完 CLOSE 后必须继续读并丢弃通道数据，否则 > 256 KiB
	// 初始窗口的在途数据永远拿不到 WINDOW 信用，relay 的 client→agent 泵
	// 阻塞在 Write 上、goroutine 永久泄漏。半关闭纪律下客户端收到 CLOSE 后
	// 仍可继续发送其在途数据，因此这里 512 KiB 必须能凭 WINDOW 归还发完。
	// 修复前 agent 不再读通道：flood 停在 256 KiB 初始信用上，3s 后失败。
	// 原始协议对端按线协议自行记账，精确模拟 relay 桥接泵的线级行为，
	// 信用归还因此可被显式断言。
	floodWithinCredit(t, clientTr, 1, 512<<10)
}

func TestForwardHalfClose(t *testing.T) {
	// 客户端半关闭（Close）→ 泵对 TCP CloseWrite → echo 服务读到 EOF 关连接
	// → TCP→通道 EOF → 泵 Close 通道 → 客户端读到 EOF
	addr := echoServer(t)
	_, clientCh, accepted := openChannelPair(t)
	agentCh := <-accepted
	go Forward(context.Background(), agentCh, addr)

	clientCh.Write([]byte("x"))
	clientCh.Close() // 半关闭：不再写，仍可读
	eof := make(chan error, 1)
	go func() {
		buf := make([]byte, 8)
		for {
			_, err := clientCh.Read(buf)
			if err != nil {
				eof <- err
				return
			}
		}
	}()
	select {
	case err := <-eof:
		if !isHalfCloseEOF(err) {
			t.Fatalf("半关闭收尾应 EOF 或 CloseError(NORMAL)，得到 %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("半关闭未传播")
	}
}

// TestForwardPeerCloseAcksNormal 回归：客户端主动 CLOSE(0x0004) 后，通道→TCP
// 方向读到 CloseError 并关闭 conn，另一方向的 Read 随即以 net.ErrClosed 失败。
// 那是自身关闭而非上游故障，必须回送 NORMAL/EOF 完成收尾，不能回发
// CLOSE(0x0005) 把客户端的正常半关闭渲染成协议错误。
func TestForwardPeerCloseAcksNormal(t *testing.T) {
	addr, _, _ := silentTCPServer(t)
	_, clientCh, chAccepted := openChannelPair(t)
	agentCh := <-chAccepted
	go Forward(context.Background(), agentCh, addr)

	clientCh.CloseReason(proto.CloseOverloaded)
	done := make(chan error, 1)
	go func() {
		buf := make([]byte, 8)
		for {
			if _, err := clientCh.Read(buf); err != nil {
				done <- err
				return
			}
		}
	}()
	select {
	case err := <-done:
		if !isHalfCloseEOF(err) {
			t.Fatalf("对端主动关闭后应回 NORMAL/EOF，收到 %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("对端关闭后 Forward 未回送收尾 CLOSE")
	}
}

// TestForwardCtxCancelClosesConn 回归：TCP 对端收到 FIN 后仍保持连接打开且不发不收时，
// ctx 取消必须关闭拨号连接，使阻塞在 conn.Read 上的泵有界退出（此前 Forward 永久挂起）。
func TestForwardCtxCancelClosesConn(t *testing.T) {
	addr, accepted, sawEOF := silentTCPServer(t)
	_, clientCh, chAccepted := openChannelPair(t)
	agentCh := <-chAccepted

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- Forward(ctx, agentCh, addr) }()

	var serverConn net.Conn
	select {
	case serverConn = <-accepted:
	case <-time.After(3 * time.Second):
		t.Fatal("拨号未到达监听端")
	}
	t.Cleanup(func() { serverConn.Close() })

	// 对端半关闭 → 通道→TCP 以 EOF 结束并发出 FIN；监听端读到 FIN 但保持连接打开。
	clientCh.Close()
	select {
	case <-sawEOF:
	case <-time.After(3 * time.Second):
		t.Fatal("通道→TCP 半关闭未传播（未收到 FIN）")
	}

	// TCP→通道方向仍阻塞在 conn.Read（对端活着但不发不收）；取消 ctx 必须有界退出。
	cancel()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("ctx 取消后 Forward 应正常收尾，得到 %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("ctx 取消后 Forward 未返回（泵挂起）")
	}
}
