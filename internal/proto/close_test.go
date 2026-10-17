package proto

import (
	"bytes"
	"errors"
	"io"
	"testing"
	"time"
)

// TestAbnormalCloseSurfacesError 对端 CLOSE(0x0001) → 读取端收到 CloseError 而非静默 EOF。
func TestAbnormalCloseSurfacesError(t *testing.T) {
	init, _, accepted := newPair(t)
	c, _ := init.OpenChannel([]byte(`{"type":"exec"}`))
	srv := recvChannel(t, accepted)
	c.closeWith(CloseUnknownMachine, false) // 用非 NORMAL 原因关
	_, err := srv.Read(make([]byte, 8))
	ce, ok := err.(*CloseError)
	if !ok || ce.Reason != CloseUnknownMachine {
		t.Fatalf("err=%v, want CloseError{0x0001}", err)
	}
}

// TestLateDataTolerated CLOSE 后迟到的 DATA/WINDOW 必须被忽略而非杀会话。
func TestLateDataTolerated(t *testing.T) {
	ti, ta := PipePair()
	acc := NewSession(ta, RoleAcceptor, HandlerFunc(func(*Channel, []byte) error { return nil }))
	init := NewSession(ti, RoleInitiator, nil)
	t.Cleanup(func() { init.Close(); acc.Close() })

	_ = rawSend(ti, Frame{Kind: KindOpen, Channel: 1, Payload: []byte(`{}`)})
	time.Sleep(50 * time.Millisecond) // 让接受方注册通道
	_ = rawSend(ti, Frame{Kind: KindClose, Channel: 1, Payload: []byte{0x00, 0x00}})
	_ = rawSend(ti, Frame{Kind: KindData, Channel: 1, Payload: []byte("late")}) // 迟到
	_ = rawSend(ti, Frame{Kind: KindWindow, Channel: 1, Payload: []byte{0, 0, 1, 0}})

	select {
	case <-acc.Done():
		t.Fatalf("会话被迟到帧杀死: %v", acc.Err())
	case <-time.After(200 * time.Millisecond):
	}
}

// TestOpenOnInitiatorKilled OPEN 到达 Initiator 角色会话 → 协议错误终止。
func TestOpenOnInitiatorKilled(t *testing.T) {
	ti, ta := PipePair()
	acc := NewSession(ta, RoleAcceptor, nil)
	init := NewSession(ti, RoleInitiator, nil)
	t.Cleanup(func() { init.Close(); acc.Close() })

	// 从对端（合法 Acceptor）向 Initiator 会话注入 OPEN——只有 Acceptor 才允许收到 OPEN
	_ = rawSend(ta, Frame{Kind: KindOpen, Channel: 1, Payload: []byte(`{}`)})
	select {
	case <-init.Done():
		// 预期：ErrProtocol
		if !errors.Is(init.Err(), ErrProtocol) {
			t.Fatalf("Err()=%v, want ErrProtocol", init.Err())
		}
	case <-time.After(testTimeout):
		t.Fatal("非法 OPEN 未终止会话")
	}
}

// TestProtocolViolationsKillSession §6.3 违规帧——channel 0 上的 DATA、非 0 通道上的
// PING/EVENT、重复 ID OPEN——一律协议错误断开。断言 Err() 为 ErrProtocol 而非仅 Done。
func TestProtocolViolationsKillSession(t *testing.T) {
	cases := []struct {
		name  string  // 子测试名
		setup []Frame // 违规帧前的先行注入（如重复 ID 需先注册通道）
		bad   Frame   // 违规帧
	}{
		{
			name: "PING 在非 0 通道",
			bad:  Frame{Kind: KindPing, Channel: 1, Payload: []byte{1, 2, 3, 4, 5, 6, 7, 8}},
		},
		{
			name: "DATA 在 channel 0",
			bad:  Frame{Kind: KindData, Channel: 0, Payload: []byte("x")},
		},
		{
			name: "EVENT 在非 0 通道",
			bad:  Frame{Kind: KindEvent, Channel: 1, Payload: []byte(`{"type":"attach","client":"c1","channels":1}`)},
		},
		{
			name: "重复 ID OPEN",
			setup: []Frame{
				{Kind: KindOpen, Channel: 1, Payload: []byte(`{"type":"exec"}`)},
			},
			bad: Frame{Kind: KindOpen, Channel: 1, Payload: []byte(`{"type":"exec"}`)},
		},
		{
			name: "OPEN 在 channel 0", // 契约钉子：channel 0 是隐式控制通道，不可 OPEN
			bad:  Frame{Kind: KindOpen, Channel: 0, Payload: []byte(`{"type":"exec"}`)},
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			ti, ta := PipePair()
			// 被动 handler（接受并保留通道）：nil handler 现在会立即回 CLOSE(0x0003)
			// 并移除通道（与 handler 拒绝同型），「重复 ID」钉子需要通道保持已注册。
			acc := NewSession(ta, RoleAcceptor, HandlerFunc(func(*Channel, []byte) error { return nil }))
			init := NewSession(ti, RoleInitiator, nil)
			t.Cleanup(func() { init.Close(); acc.Close() })

			// 管道 FIFO + 读循环顺序路由：setup 帧的注册先于违规帧的检查，无需 sleep
			for _, f := range tc.setup {
				if err := rawSend(ti, f); err != nil {
					t.Fatal(err)
				}
			}
			if err := rawSend(ti, tc.bad); err != nil {
				t.Fatal(err)
			}
			select {
			case <-acc.Done():
				if !errors.Is(acc.Err(), ErrProtocol) {
					t.Fatalf("Err()=%v, want ErrProtocol", acc.Err())
				}
			case <-time.After(testTimeout):
				t.Fatal("违规帧未终止会话")
			}
		})
	}
}

// TestHandlerRejectCloser 接受方 handler 返回错误 → 回 CLOSE(0x0003)，发起方读到 CloseError。
func TestHandlerRejectCloser(t *testing.T) {
	ti, ta := PipePair()
	acc := NewSession(ta, RoleAcceptor, HandlerFunc(func(*Channel, []byte) error {
		return io.ErrUnexpectedEOF // 任意非 nil
	}))
	init := NewSession(ti, RoleInitiator, nil)
	t.Cleanup(func() { init.Close(); acc.Close() })

	c, err := init.OpenChannel([]byte(`{"type":"tcp-forward","dialAddr":"1.2.3.4:5"}`))
	if err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(testTimeout)
	for time.Now().Before(deadline) {
		_, err := c.Read(make([]byte, 8))
		if ce, ok := err.(*CloseError); ok && ce.Reason == CloseRejected {
			return // 通过
		}
		if err != nil && err != io.EOF {
			t.Fatalf("err=%v, want CloseError{0x0003}", err)
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("未收到 REJECTED 关闭")
}

// TestNilHandlerRejectsChannel nil Handler 的 acceptor 收到 OPEN → 与 handler 返回错误同型：
// 回 CLOSE(0x0003)，发起方读到 CloseError；否则发起方写满 256 KiB 信用后永久阻塞。
func TestNilHandlerRejectsChannel(t *testing.T) {
	ti, ta := PipePair()
	acc := NewSession(ta, RoleAcceptor, nil)
	init := NewSession(ti, RoleInitiator, nil)
	t.Cleanup(func() { init.Close(); acc.Close() })

	c, err := init.OpenChannel([]byte(`{"type":"exec"}`))
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() {
		_, err := c.Read(make([]byte, 8))
		done <- err
	}()
	select {
	case err := <-done:
		ce, ok := err.(*CloseError)
		if !ok || ce.Reason != CloseRejected {
			t.Fatalf("err=%v, want CloseError{0x0003}", err)
		}
	case <-time.After(testTimeout):
		t.Fatal("nil handler 使发起方 Read 永久阻塞")
	}
	select {
	case <-acc.Done():
		t.Fatalf("nil handler 不应杀死会话: %v", acc.Err())
	default:
	}
}

// TestCloseReasonExported 导出的异常关闭出口：CloseReason(reason) 语义同
// closeWith(reason, true)——发 CLOSE(reason)、本端停止写入、仍可 Read 排空。
// P1 中继桥接 0x0001/0x0004、agent 报 0x0006（§9）依赖此 API。
func TestCloseReasonExported(t *testing.T) {
	init, _, accepted := newPair(t)
	c, _ := init.OpenChannel([]byte(`{"type":"exec"}`))
	srv := recvChannel(t, accepted)
	if err := c.CloseReason(CloseOutputLimit); err != nil {
		t.Fatal(err)
	}
	_, err := srv.Read(make([]byte, 8))
	ce, ok := err.(*CloseError)
	if !ok || ce.Reason != CloseOutputLimit {
		t.Fatalf("err=%v, want CloseError{0x0006}", err)
	}
	if _, werr := c.Write([]byte("x")); werr != io.ErrClosedPipe {
		t.Fatalf("CloseReason 后 Write err=%v, want io.ErrClosedPipe", werr)
	}
}

// TestHalfCloseLargeReverseFlow 回归：半关闭后必须保留通道至双向关闭。
// initiator 先 Close（不再写、仍可读），acceptor 反向回传 512 KiB（> 256 KiB
// 初始窗口）。acceptor 的 Write 必须靠 initiator 读数据归还的 WINDOW 继续；
// 若收到 CLOSE 即移除通道，后续 WINDOW 会被当作迟到帧丢弃，写端 sendCred
// 停在初始窗口，反向流量永久阻塞。
func TestHalfCloseLargeReverseFlow(t *testing.T) {
	init, _, accepted := newPair(t)
	ch, err := init.OpenChannel([]byte(`{"type":"exec"}`))
	if err != nil {
		t.Fatal(err)
	}
	srv := recvChannel(t, accepted)

	if err := ch.Close(); err != nil { // initiator 半关闭发送侧，仍可读
		t.Fatal(err)
	}

	payload := bytes.Repeat([]byte("x"), 512<<10)
	writeDone := make(chan error, 1)
	go func() {
		_, werr := srv.Write(payload)
		writeDone <- werr
	}()

	readDone := make(chan []byte, 1)
	go func() {
		got := make([]byte, 0, len(payload))
		buf := make([]byte, 64<<10)
		for len(got) < len(payload) {
			n, rerr := ch.Read(buf)
			got = append(got, buf[:n]...)
			if rerr != nil {
				readDone <- got
				return
			}
		}
		readDone <- got
	}()

	select {
	case werr := <-writeDone:
		if werr != nil {
			t.Fatalf("半关闭后反向写入失败: %v", werr)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("半关闭后回传 >256 KiB 阻塞：WINDOW 被当作迟到帧丢弃")
	}
	select {
	case got := <-readDone:
		if !bytes.Equal(got, payload) {
			t.Fatalf("反向数据不一致：读到 %d 字节，期望 %d", len(got), len(payload))
		}
	case <-time.After(3 * time.Second):
		t.Fatal("半关闭后反向读取超时")
	}
}

// TestBidirectionalHalfClose 双向独立半关闭，各端各读尽一次。
func TestBidirectionalHalfClose(t *testing.T) {
	init, _, accepted := newPair(t)
	c, _ := init.OpenChannel([]byte(`{"type":"exec"}`))
	srv := recvChannel(t, accepted)

	c.Write([]byte("abc"))
	c.Close()
	got, err := io.ReadAll(srv)
	if err != nil || string(got) != "abc" {
		t.Fatalf("srv got=%q err=%v", got, err)
	}
	srv.Write([]byte("def"))
	srv.Close()
	got2, err := io.ReadAll(c)
	if err != nil || string(got2) != "def" {
		t.Fatalf("cli got=%q err=%v", got2, err)
	}
}
