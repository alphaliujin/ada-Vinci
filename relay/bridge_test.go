package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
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
	go drainAndEchoSync(t, ch)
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
	if got["type"] != "attach" || clientID != "unknown-host" {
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

// expectCloseReason 读取通道并断言收到指定原因码的 CloseError。
func expectCloseReason(t *testing.T, ch *proto.Channel, want uint16) {
	t.Helper()
	buf := make([]byte, 4096)
	for {
		_, err := ch.Read(buf)
		if err == nil {
			continue // 排空缓冲
		}
		var ce *proto.CloseError
		if !errors.As(err, &ce) {
			t.Fatalf("Read err = %v, want CloseError{0x%04x}", err, want)
		}
		if ce.Reason != want {
			t.Fatalf("CloseError.Reason = 0x%04x, want 0x%04x", ce.Reason, want)
		}
		return
	}
}

// expectCloseReasonBounded 同 expectCloseReason，但读取有界，回归时快速失败而不是挂住。
func expectCloseReasonBounded(t *testing.T, ch *proto.Channel, want uint16) {
	t.Helper()
	type result struct {
		reason uint16
		err    error
	}
	done := make(chan result, 1)
	go func() {
		buf := make([]byte, 4096)
		for {
			_, err := ch.Read(buf)
			if err == nil {
				continue
			}
			var ce *proto.CloseError
			if errors.As(err, &ce) {
				done <- result{reason: ce.Reason}
			} else {
				done <- result{err: err}
			}
			return
		}
	}()
	select {
	case got := <-done:
		if got.err != nil {
			t.Fatalf("Read err = %v, want CloseError{0x%04x}", got.err, want)
		}
		if got.reason != want {
			t.Fatalf("CloseError.Reason = 0x%04x, want 0x%04x", got.reason, want)
		}
	case <-time.After(testTimeout):
		t.Fatalf("未在 %v 内收到 CLOSE(0x%04x)", testTimeout, want)
	}
}

// TestBridgeUnknownMachine 目标未注册 → client 侧 CLOSE(0x0001)（§9）。
func TestBridgeUnknownMachine(t *testing.T) {
	r := startRelay(t, nil)
	clientSess := dialClient(t, r)
	ch := openExec(t, clientSess, "nope") // 未注册的机器名
	expectCloseReason(t, ch, proto.CloseUnknownMachine)
}

// TestBridgeInvalidOpenPayload 未知通道类型 → client 侧 CLOSE(0x0003)。
func TestBridgeInvalidOpenPayload(t *testing.T) {
	r := startRelay(t, nil)
	clientSess := dialClient(t, r)
	ch, err := clientSess.OpenChannel([]byte(`{"type":"weird","target":"web-server"}`))
	if err != nil {
		t.Fatal(err)
	}
	expectCloseReason(t, ch, proto.CloseRejected)
}

// drainAndEchoSync 同步版：在当前 goroutine 排空并回 CLOSE（调用方需等到桥接收尾时用）。
func drainAndEchoSync(t *testing.T, ch *proto.Channel) {
	t.Helper()
	buf := make([]byte, 4096)
	for {
		if _, err := ch.Read(buf); err != nil {
			ch.Close()
			return
		}
	}
}

// waitClientChannels 轮询直到服务端记录的 client 通道计数达到 want（等桥接收尾的确定性手段）。
func waitClientChannels(t *testing.T, r *testRelay, want int) {
	t.Helper()
	deadline := time.Now().Add(testTimeout)
	for {
		_, clients := r.srv.reg.Snapshot()
		if len(clients) == 1 && clients[0].Channels == want {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("通道计数未到 %d: %+v", want, clients)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// TestBridgeChannelLimit 超过 max_channels_per_conn → CLOSE(0x0004)。
// 同时钉子验证：底库对已发 OVERLOADED 的通道不再补发 REJECTED（原因码恰为 0x0004）。
// 计数语义：服务端从 OPEN 受理计数到桥接收尾（对端回 CLOSE 之后）——释放要等泵收尾。
func TestBridgeChannelLimit(t *testing.T) {
	r := startRelay(t, func(c *Config) { c.Limits.MaxChannelsPerConn = 3 })
	_, chans := dialAgent(t, r, testMachineName, testMachineToken)
	clientSess := dialClient(t, r)

	clientChs := make([]*proto.Channel, 0, 3)
	sides := make([]agentSide, 0, 3)
	for i := 0; i < 3; i++ {
		clientChs = append(clientChs, openExec(t, clientSess, testMachineName))
		sides = append(sides, waitChannel(t, chans))
	}
	waitClientChannels(t, r, 3)

	// 第 4 条：超限
	chOver := openExec(t, clientSess, testMachineName)
	expectCloseReason(t, chOver, proto.CloseOverloaded)

	// 释放一条（agent 按半关闭纪律回 CLOSE，等桥接收尾完成）→ 名额恢复
	clientChs[0].Close()
	drainAndEchoSync(t, sides[0].ch)
	waitClientChannels(t, r, 2)

	chAgain := openExec(t, clientSess, testMachineName)
	waitChannel(t, chans) // 第 4 条活通道成功建立（未再被 0x0004 拒绝）
	chAgain.Close()
}

// TestBridgeAgentChannelLimit 单台机器的桥接通道总数超限 → CLOSE(0x0004)。
func TestBridgeAgentChannelLimit(t *testing.T) {
	r := startRelay(t, func(c *Config) { c.Limits.MaxChannelsPerAgent = 2 })
	_, chans := dialAgent(t, r, testMachineName, testMachineToken)
	clientSess := dialClient(t, r)

	clientChs := make([]*proto.Channel, 0, 2)
	sides := make([]agentSide, 0, 2)
	for i := 0; i < 2; i++ {
		clientChs = append(clientChs, openExec(t, clientSess, testMachineName))
		sides = append(sides, waitChannel(t, chans))
	}
	waitClientChannels(t, r, 2)

	chOver := openExec(t, clientSess, testMachineName)
	expectCloseReason(t, chOver, proto.CloseOverloaded)

	clientChs[0].Close()
	drainAndEchoSync(t, sides[0].ch)
	waitClientChannels(t, r, 1)
	chAgain := openExec(t, clientSess, testMachineName)
	waitChannel(t, chans)
	chAgain.Close()
}

// TestBridgeGlobalChannelLimit 全局桥接通道总数超限 → CLOSE(0x0004)。
func TestBridgeGlobalChannelLimit(t *testing.T) {
	r := startRelay(t, func(c *Config) { c.Limits.MaxChannelsTotal = 2 })
	_, chans := dialAgent(t, r, testMachineName, testMachineToken)
	clientSess := dialClient(t, r)

	clientChs := make([]*proto.Channel, 0, 2)
	sides := make([]agentSide, 0, 2)
	for i := 0; i < 2; i++ {
		clientChs = append(clientChs, openExec(t, clientSess, testMachineName))
		sides = append(sides, waitChannel(t, chans))
	}
	waitClientChannels(t, r, 2)

	chOver := openExec(t, clientSess, testMachineName)
	expectCloseReason(t, chOver, proto.CloseOverloaded)

	clientChs[0].Close()
	drainAndEchoSync(t, sides[0].ch)
	waitClientChannels(t, r, 1)
	chAgain := openExec(t, clientSess, testMachineName)
	waitChannel(t, chans)
	chAgain.Close()
}

// TestOpenBeforeRegister 注册前的 OPEN → 服务端关闭整条会话（§5 严格门禁）。
func TestOpenBeforeRegister(t *testing.T) {
	r := startRelay(t, nil)
	sess := dialRaw(t, r, "/client", testClientToken, proto.RoleInitiator)
	ch := openExec(t, sess, testMachineName) // 未注册就开通道

	select {
	case <-sess.Done():
	case <-time.After(testTimeout):
		t.Fatal("注册前的 OPEN 未导致会话关闭")
	}
	if _, err := ch.Read(make([]byte, 16)); err == nil {
		t.Fatal("会话已死，通道 Read 应报错")
	}
}

// TestAgentOpenBeforeRegister agent 连接注册前的 OPEN → 整条会话关闭（§5/§6.1）。
// 本地 Session 故意用 initiator 角色模拟不守方向的恶意 agent；服务端必须拒绝。
func TestAgentOpenBeforeRegister(t *testing.T) {
	r := startRelay(t, nil)
	sess := dialRaw(t, r, "/agent", testMachineToken, proto.RoleInitiator)
	ch, err := sess.OpenChannel([]byte(`{"type":"exec"}`))
	if err != nil {
		t.Fatalf("OpenChannel: %v", err)
	}

	select {
	case <-sess.Done():
	case <-time.After(testTimeout):
		t.Fatal("agent 注册前的 OPEN 未导致会话关闭")
	}
	if _, err := ch.Read(make([]byte, 16)); err == nil {
		t.Fatal("会话已死，通道 Read 应报错")
	}
}

// TestAgentOpenAfterRegister agent 连接上只有 relay 可发起 OPEN：
// 注册后的入站 OPEN 仍是方向违规，关闭整条会话（§6.1）。
func TestAgentOpenAfterRegister(t *testing.T) {
	r := startRelay(t, nil)
	sess := dialRaw(t, r, "/agent", testMachineToken, proto.RoleInitiator)
	sendEvent(t, sess, proto.NewRegisterEvent(roleAgent, testMachineName))
	if got := waitEvent(t, sess); got["type"] != "registered" {
		t.Fatalf("期望 registered，得到 %v", got)
	}
	if _, err := sess.OpenChannel([]byte(`{"type":"exec"}`)); err != nil {
		t.Fatalf("OpenChannel: %v", err)
	}

	select {
	case <-sess.Done():
	case <-time.After(testTimeout):
		t.Fatal("agent 注册后的 OPEN 未导致会话关闭")
	}
}

// TestAgentDeathMidBridge 机器死亡 → client 侧 CLOSE(0x0001)（DEFER #2 的核心验证：
// 与正常半关闭的 EOF 必须在 pump 中分岔）。
func TestAgentDeathMidBridge(t *testing.T) {
	r := startRelay(t, nil)
	agentSess, chans := dialAgent(t, r, testMachineName, testMachineToken)
	clientSess := dialClient(t, r)
	ch := openExec(t, clientSess, testMachineName)
	side := waitChannel(t, chans)

	// 建立双向数据后猝死 agent（不发通道 CLOSE）
	ch.Write([]byte("ping"))
	readExactly(t, side.ch, []byte("ping"))
	agentSess.Close()

	// client 侧必须看到 0x0001 而非干净 EOF
	expectCloseReason(t, ch, proto.CloseUnknownMachine)

	// client 回 CLOSE 完成解链；会话本身仍存活（client 不受机器死亡牵连）
	ch.Close()
	select {
	case <-clientSess.Done():
		t.Fatalf("client 会话不应因机器死亡而终止: %v", clientSess.Err())
	case <-time.After(100 * time.Millisecond):
	}

	// 注册表在 agent 侧清理完成后不再有该机器
	deadline := time.Now().Add(testTimeout)
	for r.srv.reg.Machine(testMachineName) != nil {
		if time.Now().After(deadline) {
			t.Fatal("机器死亡后注册表未清理")
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// TestClientDeathMidBridge client 猝死 → agent 侧通道读到 EOF（NORMAL，非错误）。
func TestClientDeathMidBridge(t *testing.T) {
	r := startRelay(t, nil)
	_, chans := dialAgent(t, r, testMachineName, testMachineToken)
	clientSess := dialClient(t, r)
	ch := openExec(t, clientSess, testMachineName)
	side := waitChannel(t, chans)

	side.ch.Write([]byte("hello"))
	readExactly(t, ch, []byte("hello"))
	clientSess.Close()

	if _, err := side.ch.Read(make([]byte, 16)); !errors.Is(err, io.EOF) {
		t.Fatalf("agent Read = %v, want io.EOF（client 消失按 NORMAL 处理）", err)
	}
	side.ch.Close() // 回 CLOSE 完成解链
}

func dialClientWithHashes(t *testing.T, r *testRelay, hashes []string) *proto.Session {
	t.Helper()
	sess := dialRaw(t, r, "/client", testClientToken, proto.RoleInitiator)
	ev := proto.NewRegisterEvent(roleClient, "")
	ev.MachineTokenHashes = hashes
	sendEvent(t, sess, ev)
	if got := waitEvent(t, sess); got["type"] != "registered" {
		t.Fatalf("期望 registered，得到 %v", got)
	}
	return sess
}

func dialAgentWithChansAs(t *testing.T, r *testRelay, name, token, hostname, privateIP string) (*proto.Session, <-chan agentSide) {
	t.Helper()
	chans := make(chan agentSide, 8)
	sess := proto.NewSession(dialWS(t, r.wsURL+"/agent", token), proto.RoleAcceptor,
		proto.HandlerFunc(func(ch *proto.Channel, open []byte) error {
			chans <- agentSide{ch: ch, open: open}
			return nil
		}))
	t.Cleanup(func() { sess.Close() })
	ev := proto.NewRegisterEvent(roleAgent, name)
	ev.Hostname, ev.PrivateIP = hostname, privateIP
	ev.OS, ev.Arch, ev.AgentVersion = "linux", "amd64", "0.1.0"
	sendEvent(t, sess, ev)
	if got := waitEvent(t, sess); got["type"] != "registered" {
		t.Fatalf("期望 registered，得到 %v", got)
	}
	return sess, chans
}

// TestBridgeRejectsUnimportedMachineAsUnknown 未导入 token 的机器对 OPEN 表现为离线：
// 原因码必须是 0x0001，而不是 0x0002（不暴露机器存在）。
func TestBridgeRejectsUnimportedMachineAsUnknown(t *testing.T) {
	r := startScopedRelay(t)
	dialAgent(t, r, testMachineName, testMachineToken)
	clientSess := dialClient(t, r) // 不带哈希

	ch := openExec(t, clientSess, testMachineName)
	expectCloseReasonBounded(t, ch, proto.CloseUnknownMachine)
}

func TestBridgeAllowsImportedMachine(t *testing.T) {
	r := startScopedRelay(t)
	_, chans := dialAgent(t, r, testMachineName, testMachineToken)
	clientSess := dialClientWithHashes(t, r, []string{hashToken(testMachineToken)})

	ch := openExec(t, clientSess, testMachineName)
	side := waitChannel(t, chans)
	side.ch.Close()
	ch.Close()
}

// TestBridgeSharedTokenShowsAndAllowsAll 共用同一 token 的机器一次导入全部可见、
// 全部可 OPEN；不同 token 的机器在发现中不出现，直接 OPEN 得到 0x0001。
func TestBridgeSharedTokenShowsAndAllowsAll(t *testing.T) {
	r := startScopedRelay(t)
	_, chansA := dialAgentWithChansAs(t, r, testMachineName, testMachineToken, "web-01", "")
	_, chansB := dialAgentWithChansAs(t, r, testMachineName, testMachineToken, "web-02", "10.9.9.9")
	dialAgentAs(t, r, testOtherMachineName, testOtherMachineToken, "web-03", "10.9.9.10")

	clientSess := dialClientWithHashes(t, r, []string{hashToken(testMachineToken)})

	resp, body := getDiscoveryWithHashes(t, r, testClientToken, hashToken(testMachineToken))
	if resp.StatusCode != 200 {
		t.Fatalf("发现接口 = %d（%s）", resp.StatusCode, body)
	}
	if got := mustParse(t, body); len(got.Machines) != 2 {
		t.Fatalf("共用 token 应返回两台机器，得到 %+v", got.Machines)
	}

	chA := openExec(t, clientSess, "web-01")
	waitChannel(t, chansA).ch.Close()
	chA.Close()
	chB := openExec(t, clientSess, "web-02（10.9.9.9）")
	waitChannel(t, chansB).ch.Close()
	chB.Close()

	chC := openExec(t, clientSess, "web-03（10.9.9.10）")
	expectCloseReasonBounded(t, chC, proto.CloseUnknownMachine)
}

func TestRegisterRejectsInvalidMachineTokenHashes(t *testing.T) {
	r := startScopedRelay(t)
	sess := dialRaw(t, r, "/client", testClientToken, proto.RoleInitiator)
	ev := proto.NewRegisterEvent(roleClient, "")
	ev.MachineTokenHashes = []string{"bad"}
	sendEvent(t, sess, ev)

	got := waitEvent(t, sess)
	if got["type"] != "error" || got["code"] != "INVALID_MACHINE_TOKEN_HASHES" {
		t.Fatalf("期望 INVALID_MACHINE_TOKEN_HASHES error，得到 %v", got)
	}
	select {
	case <-sess.Done():
	case <-time.After(testTimeout):
		t.Fatal("非法哈希列表应关闭会话")
	}
}

func TestRegisterAllModeIgnoresMalformedHashes(t *testing.T) {
	r := startRelay(t, nil) // all
	_, chans := dialAgent(t, r, testMachineName, testMachineToken)
	clientSess := dialClientWithHashes(t, r, []string{"bad"})

	ch := openExec(t, clientSess, testMachineName)
	waitChannel(t, chans).ch.Close()
	ch.Close()
}
