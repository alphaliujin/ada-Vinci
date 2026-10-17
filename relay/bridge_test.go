package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"strings"
	"testing"
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
)

// pattern 生成确定性内容序列。
func pattern(n int) []byte {
	b := make([]byte, n)
	for i := range b {
		b[i] = byte(i*7 + 1)
	}
	return b
}

// readExactly 从通道读到恰好 len(want) 字节并比对。
func readExactly(t *testing.T, ch *proto.Channel, want []byte) {
	t.Helper()
	readExactlyChunked(t, ch, want, proto.MaxPayload)
}

// readExactlyChunked 以小缓冲读取（迫使 WINDOW 信用频繁周转）。
func readExactlyChunked(t *testing.T, ch *proto.Channel, want []byte, chunk int) {
	t.Helper()
	got := make([]byte, 0, len(want))
	buf := make([]byte, chunk)
	for len(got) < len(want) {
		n, err := ch.Read(buf)
		if err != nil {
			t.Fatalf("Read: %v（已读 %d/%d）", err, len(got), len(want))
		}
		got = append(got, buf[:n]...)
	}
	if !bytes.Equal(got, want) {
		t.Fatalf("字节不一致：%d 字节中首个差异位置 %d", len(want), firstDiff(got, want))
	}
}

func firstDiff(a, b []byte) int {
	for i := range a {
		if i >= len(b) || a[i] != b[i] {
			return i
		}
	}
	return -1
}

// drainAndEcho 模拟真实 agent/client 端泵的收尾（§6.3 半关闭纪律）：
// 持续读到 EOF/错误后回 CLOSE，解开对侧泵。
func drainAndEcho(t *testing.T, ch *proto.Channel) {
	t.Helper()
	go func() {
		buf := make([]byte, 4096)
		for {
			if _, err := ch.Read(buf); err != nil {
				ch.Close()
				return
			}
		}
	}()
}

// waitChannel 等假 agent 收到入站通道。
func waitChannel(t *testing.T, chans <-chan agentSide) agentSide {
	t.Helper()
	select {
	case s := <-chans:
		return s
	case <-time.After(testTimeout):
		t.Fatal("agent 未收到 OPEN")
	}
	return agentSide{}
}

// openExec 从 client 会话发起一条 exec 通道。
func openExec(t *testing.T, sess *proto.Session, target string) *proto.Channel {
	t.Helper()
	payload, _ := json.Marshal(map[string]any{"type": "exec", "target": target})
	ch, err := sess.OpenChannel(payload)
	if err != nil {
		t.Fatalf("OpenChannel: %v", err)
	}
	return ch
}

func TestBridgeExecRoundtrip(t *testing.T) {
	r := startRelay(t, nil)
	_, chans := dialAgent(t, r, testMachineName, testMachineToken)
	clientSess := dialClient(t, r)

	// 未知字段透传 + target 剥离（一次测掉 ForwardedJSON 的两个契约）
	ch, err := clientSess.OpenChannel([]byte(`{"type":"exec","target":"web-server","note":"keep","n":1}`))
	if err != nil {
		t.Fatal(err)
	}
	side := waitChannel(t, chans)
	var m map[string]any
	if err := json.Unmarshal(side.open, &m); err != nil {
		t.Fatalf("OPEN 非 JSON: %v", err)
	}
	if _, has := m["target"]; has {
		t.Fatalf("target 未剥离: %s", side.open)
	}
	if m["type"] != "exec" || m["note"] != "keep" {
		t.Fatalf("forwarded 异常: %s", side.open)
	}

	// client → agent
	msg := []byte("hello bridge 你好")
	if _, err := ch.Write(msg); err != nil {
		t.Fatal(err)
	}
	readExactly(t, side.ch, msg)

	// agent → client（整帧 32 KiB）
	big := pattern(proto.MaxPayload)
	if _, err := side.ch.Write(big); err != nil {
		t.Fatal(err)
	}
	readExactly(t, ch, big)

	// NORMAL 关闭透传：client Close → agent 读到 EOF
	ch.Close()
	if _, err := side.ch.Read(make([]byte, 16)); !errors.Is(err, io.EOF) {
		t.Fatalf("agent Read = %v, want io.EOF", err)
	}
}

func TestBridgeFlowControl1MiB(t *testing.T) {
	r := startRelay(t, nil)
	_, chans := dialAgent(t, r, testMachineName, testMachineToken)
	clientSess := dialClient(t, r)
	ch := openExec(t, clientSess, testMachineName)
	side := waitChannel(t, chans)

	const total = 1 << 20
	data := pattern(total)

	// client → agent：1 MiB 经两跳流控（各方向初始信用仅 256 KiB）
	writeErr := make(chan error, 1)
	go func() { _, err := ch.Write(data); writeErr <- err }()
	readExactlyChunked(t, side.ch, data, 4096)
	if err := <-writeErr; err != nil {
		t.Fatalf("client Write: %v", err)
	}

	// agent → client：反向 1 MiB
	writeErr = make(chan error, 1)
	go func() { _, err := side.ch.Write(data); writeErr <- err }()
	readExactlyChunked(t, ch, data, 4096)
	if err := <-writeErr; err != nil {
		t.Fatalf("agent Write: %v", err)
	}

	// 收尾 + 计数核对
	ch.Close()
	drainAndEcho(t, side.ch)
	m := r.srv.reg.Machine(testMachineName)
	if got := m.snapshot().BytesToAgent; got != total {
		t.Errorf("BytesToAgent = %d, want %d", got, total)
	}
	_, clients := r.srv.reg.Snapshot()
	if len(clients) != 1 || clients[0].BytesOut != total || clients[0].BytesIn != total {
		t.Errorf("client 计数异常: %+v", clients)
	}
}

func TestBridgeAgentToClientNormalClose(t *testing.T) {
	r := startRelay(t, nil)
	_, chans := dialAgent(t, r, testMachineName, testMachineToken)
	clientSess := dialClient(t, r)
	ch := openExec(t, clientSess, testMachineName)
	side := waitChannel(t, chans)

	side.ch.Write([]byte("bye"))
	readExactly(t, ch, []byte("bye"))

	// agent 端正常关闭 → client 读到 EOF（NORMAL 透传）
	side.ch.Close()
	if _, err := ch.Read(make([]byte, 16)); !errors.Is(err, io.EOF) {
		t.Fatalf("client Read = %v, want io.EOF", err)
	}
	ch.Close() // 回 CLOSE，解开对侧泵
}

func TestBridgeAttachDetach(t *testing.T) {
	r := startRelay(t, nil)
	agentSess, chans := dialAgent(t, r, testMachineName, testMachineToken)
	clientSess := dialClient(t, r)

	// 第一条通道 → attach（带 client id 与 channels=1）
	ch1 := openExec(t, clientSess, testMachineName)
	side1 := waitChannel(t, chans)
	got := waitEvent(t, agentSess)
	clientID, _ := got["client"].(string)
	if got["type"] != "attach" || !strings.HasPrefix(clientID, "client-") {
		t.Fatalf("期望 attach 事件，得到 %v", got)
	}
	if n, _ := got["channels"].(float64); n != 1 {
		t.Fatalf("attach.channels = %v, want 1", got["channels"])
	}

	// 第二条通道 → 无新事件（attach 是机器级、首条触发）
	ch2 := openExec(t, clientSess, testMachineName)
	side2 := waitChannel(t, chans)
	select {
	case ev := <-agentSess.Events():
		t.Fatalf("第二条通道不应触发事件: %s", ev)
	case <-time.After(150 * time.Millisecond):
	}

	// 关第一条（非最后）→ 无 detach
	ch1.Close()
	drainAndEcho(t, side1.ch)
	select {
	case ev := <-agentSess.Events():
		t.Fatalf("非最后一条通道不应触发事件: %s", ev)
	case <-time.After(150 * time.Millisecond):
	}

	// 关最后一条 → detach（同一 client id）
	ch2.Close()
	drainAndEcho(t, side2.ch)
	got = waitEvent(t, agentSess)
	if got["type"] != "detach" || got["client"] != clientID {
		t.Fatalf("期望 detach %s，得到 %v", clientID, got)
	}
}
