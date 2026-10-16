package transport

import (
	"errors"
	"sync/atomic"
	"testing"
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
)

// TestKeepaliveSuccessAndTimeout 对端先回 PONG（成功轮次回调 onAlive），
// 停止回应后 Keepalive 以 ErrPingTimeout 退出。
func TestKeepaliveSuccessAndTimeout(t *testing.T) {
	a, b := proto.PipePair()
	sess := proto.NewSession(a, proto.RoleInitiator, nil)
	t.Cleanup(func() { sess.Close() })

	stop := make(chan struct{})
	// 原始对端：在 proto.Session 之下手工解析帧并回 PONG（验证线上字节格式）。
	go func() {
		for {
			buf, err := b.Recv()
			if err != nil {
				return
			}
			f, err := proto.Decode(buf)
			if err != nil {
				return
			}
			if f.Kind != proto.KindPing {
				continue
			}
			select {
			case <-stop:
				return // 静默：不再回应
			default:
			}
			b.Send(proto.Frame{Kind: proto.KindPong, Payload: f.Payload}.Encode())
		}
	}()

	var alive atomic.Int64
	done := make(chan error, 1)
	go func() { done <- Keepalive(sess, 10*time.Millisecond, 50*time.Millisecond, func() { alive.Add(1) }) }()

	deadline := time.After(testTimeout)
	for alive.Load() < 3 {
		select {
		case <-deadline:
			t.Fatalf("3 轮心跳未完成，alive=%d", alive.Load())
		default:
			time.Sleep(5 * time.Millisecond)
		}
	}

	close(stop)
	select {
	case err := <-done:
		if !errors.Is(err, proto.ErrPingTimeout) {
			t.Fatalf("Keepalive err = %v, want ErrPingTimeout", err)
		}
	case <-time.After(testTimeout):
		t.Fatal("Keepalive 未在静默对端上退出")
	}
}

// TestKeepaliveStopsOnSessionClose 会话被关闭后 Keepalive 立即退出（不依赖 timeout）。
func TestKeepaliveStopsOnSessionClose(t *testing.T) {
	a, b := proto.PipePair()
	_ = b
	sess := proto.NewSession(a, proto.RoleInitiator, nil)

	done := make(chan error, 1)
	go func() { done <- Keepalive(sess, time.Hour, time.Hour, nil) }()
	time.Sleep(20 * time.Millisecond) // 让 Keepalive 进入首轮 Ping 等待
	sess.Close()
	select {
	case <-done:
		// nil（主动关闭）或会话错误均可，快速退出即通过
	case <-time.After(testTimeout):
		t.Fatal("Keepalive 未随会话关闭退出")
	}
}
