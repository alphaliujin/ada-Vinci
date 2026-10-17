package agent

import (
	"context"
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

func TestForwardDialFailRejected(t *testing.T) {
	_, clientCh, accepted := openChannelPair(t)
	agentCh := <-accepted
	go Forward(context.Background(), agentCh, "127.0.0.1:1") // 无监听，必然拒绝
	buf := make([]byte, 16)
	n, err := clientCh.Read(buf)
	if err == nil {
		t.Fatalf("应收到 CLOSE 错误，读到 %q", buf[:n])
	}
	ce, ok := err.(*proto.CloseError)
	if !ok || ce.Reason != proto.CloseRejected {
		t.Fatalf("应 CloseRejected: %v", err)
	}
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
