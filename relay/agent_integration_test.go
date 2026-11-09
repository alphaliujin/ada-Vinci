package main

// P2 全链路验收测试：真 relay（P1 harness）+ 真 agent.Run（Task 14）+ 真 execengine
//（Task 6-12），全部经真实 WebSocket 桥接。
//
// 两条用例都是黑盒端到端：不触碰 relay/agent/execengine 内部状态（除 agent.Status
// 快照），以 client 会话 + MCP NDJSON 协议验证线上行为。

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/alpha/ada-vinci/internal/agent"
	"github.com/alpha/ada-vinci/internal/proto"
)

// integrationWait 单步等待上限；-race 下留足余量，但保证所有等待都有界。
const integrationWait = 10 * time.Second

// startIntegrationAgent 起真 agent 并等到 StateConnected（注册完成）。
func startIntegrationAgent(t *testing.T, r *testRelay) *agent.Agent {
	t.Helper()
	cfg := &agent.Config{RelayURL: r.wsURL, Token: testMachineToken, Name: testMachineName}
	opts := agent.DefaultOptions()
	opts.RegisterTimeout = 2 * time.Second
	a := agent.New(cfg, opts)
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	go func() { _ = a.Run(ctx) }()
	waitAgentState(t, a, agent.StateConnected)
	return a
}

// waitAgentState 轮询 agent 状态快照直到达到 want。
func waitAgentState(t *testing.T, a *agent.Agent, want agent.RelayState) {
	t.Helper()
	deadline := time.Now().Add(integrationWait)
	for a.Status().State != want {
		if time.Now().After(deadline) {
			t.Fatalf("等 agent 状态 %v 超时，当前 %+v", want, a.Status())
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// waitAgentCount 轮询 agent 的 AttachedCount 直到达到 want。
func waitAgentCount(t *testing.T, a *agent.Agent, want int) {
	t.Helper()
	deadline := time.Now().Add(integrationWait)
	for {
		if s := a.Status(); s.AttachedCount == want {
			return
		} else if time.Now().After(deadline) {
			t.Fatalf("等 AttachedCount=%d 超时，当前 %+v", want, s)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// mcpConn 集成测试的 MCP 客户端：NDJSON 写 + 后台逐行读入 msgs。
type mcpConn struct {
	t    *testing.T
	ch   *proto.Channel
	w    *bufio.Writer
	msgs chan map[string]any
}

// dialMCP 在已建立的 exec 通道上启动 MCP 客户端（读循环）。
func dialMCP(t *testing.T, ch *proto.Channel) *mcpConn {
	t.Helper()
	c := &mcpConn{t: t, ch: ch, w: bufio.NewWriter(ch), msgs: make(chan map[string]any, 256)}
	go func() {
		br := bufio.NewReader(ch)
		for {
			line, err := br.ReadBytes('\n')
			if len(line) > 0 {
				var m map[string]any
				if json.Unmarshal(line, &m) == nil {
					c.msgs <- m
				}
			}
			if err != nil {
				close(c.msgs) // 通道终结（EOF 或 CloseError）
				return
			}
		}
	}()
	return c
}

// send 发送一条 JSON-RPC 请求。
func (c *mcpConn) send(id int, method string, params any) {
	c.t.Helper()
	b, err := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": id, "method": method, "params": params})
	if err != nil {
		c.t.Fatalf("序列化请求 id=%d: %v", id, err)
	}
	if _, err := c.w.Write(append(b, '\n')); err != nil {
		c.t.Fatalf("写请求 id=%d: %v", id, err)
	}
	if err := c.w.Flush(); err != nil {
		c.t.Fatalf("flush 请求 id=%d: %v", id, err)
	}
}

// awaitResponse 读取消息直到拿到 id 对应的响应；期间累积 ada/stdout、ada/stderr
// 流式通知到 out（键 "stdout"/"stderr"）。通知与响应交错到达，顺序由引擎保证
// （exec 的输出通知先于最终响应上线）。
func (c *mcpConn) awaitResponse(id int, out map[string]string) map[string]any {
	c.t.Helper()
	timeout := time.After(integrationWait)
	for {
		select {
		case m, ok := <-c.msgs:
			if !ok {
				c.t.Fatalf("等待响应 id=%d 前通道终结", id)
			}
			if m["id"] == nil { // 通知
				c.collectNotification(m, out)
				continue
			}
			got, ok := m["id"].(float64)
			if !ok {
				c.t.Fatalf("响应 id 非数字: %v", m)
			}
			if int(got) != id {
				c.t.Fatalf("期望响应 id=%d，得到 %v: %v", id, m["id"], m)
			}
			if e, ok := m["error"]; ok && e != nil {
				c.t.Fatalf("响应 id=%d 错误: %v", id, e)
			}
			return m
		case <-timeout:
			c.t.Fatalf("等待响应 id=%d 超时", id)
		}
	}
}

// collectNotification 解码流式输出通知。
func (c *mcpConn) collectNotification(m map[string]any, out map[string]string) {
	method, _ := m["method"].(string)
	key := ""
	switch method {
	case "ada/stdout":
		key = "stdout"
	case "ada/stderr":
		key = "stderr"
	default:
		return
	}
	params, _ := m["params"].(map[string]any)
	data, _ := params["data"].(string)
	raw, err := base64.StdEncoding.DecodeString(data)
	if err != nil {
		c.t.Fatalf("%s 通知 data 非 base64: %v", method, err)
	}
	out[key] += string(raw)
}

// initialize 完成 MCP 握手并校验响应结构。
func (c *mcpConn) initialize(id int, serverName string) map[string]any {
	c.t.Helper()
	c.send(id, "initialize", map[string]any{"protocolVersion": "2025-06-18"})
	resp := c.awaitResponse(id, map[string]string{})
	result, ok := resp["result"].(map[string]any)
	if !ok {
		c.t.Fatalf("initialize 响应缺少 result: %v", resp)
	}
	if result["protocolVersion"] != "2025-06-18" {
		c.t.Fatalf("initialize.protocolVersion = %v, want 2025-06-18", result["protocolVersion"])
	}
	info, _ := result["serverInfo"].(map[string]any)
	if info == nil || info["name"] != serverName {
		c.t.Fatalf("initialize 响应缺少 serverInfo.name=%s: %v", serverName, resp)
	}
	return result
}

// assertNormalClose 客户端半关闭通道后，读取必须以 io.EOF 收尾：
// 对端 CLOSE(NORMAL, 0x0000) 经 relay 透传回 client；非 NORMAL 原因会以
// *proto.CloseError 浮现，因此 EOF 断言同时钉死「NORMAL 关闭按序收尾」。
func assertNormalClose(t *testing.T, ch *proto.Channel) {
	t.Helper()
	if err := ch.Close(); err != nil {
		t.Fatalf("关闭通道: %v", err)
	}
	readErr := make(chan error, 1)
	go func() {
		buf := make([]byte, 4096)
		for {
			if _, err := ch.Read(buf); err != nil {
				readErr <- err
				return
			}
		}
	}()
	select {
	case err := <-readErr:
		if !errors.Is(err, io.EOF) {
			t.Fatalf("通道收尾 = %v，期望 io.EOF（NORMAL 关闭）", err)
		}
	case <-time.After(integrationWait):
		t.Fatal("通道关闭后未在期限内收尾（对端未回 CLOSE）")
	}
}

// TestIntegrationExecRoundtrip 主用例：client → relay → agent → execengine，
// initialize + tools/call exec 真实执行 echo，流式 stdout 回传与最终响应对齐。
func TestIntegrationExecRoundtrip(t *testing.T) {
	r := startRelay(t, nil)
	a := startIntegrationAgent(t, r)

	client := dialClient(t, r)
	ch, err := client.OpenChannel([]byte(`{"type":"exec","target":"` + testMachineName + `"}`))
	if err != nil {
		t.Fatalf("OpenChannel: %v", err)
	}
	// relay 先发 attach 后桥接（registered 先于 attach 的时序钉子）：
	// agent 必须把本次接入计为 1，而不是停留在 0 或提前累加。
	waitAgentCount(t, a, 1)

	c := dialMCP(t, ch)
	c.initialize(1, "agent")

	c.send(2, "tools/call", map[string]any{
		"name": "exec",
		"arguments": map[string]any{
			"command": "echo",
			"args":    []string{"integration-hello"},
		},
	})
	out := map[string]string{}
	resp := c.awaitResponse(2, out)
	result, ok := resp["result"].(map[string]any)
	if !ok {
		t.Fatalf("exec 响应缺少 result: %v", resp)
	}
	if code, _ := result["exitCode"].(float64); code != 0 {
		t.Fatalf("exec exitCode = %v, want 0（响应 %v）", result["exitCode"], resp)
	}
	if truncated, _ := result["truncated"].(bool); truncated {
		t.Fatalf("exec 输出被截断: %v", resp)
	}
	// Windows 的 cmd 内建 echo 输出 CRLF，GBK 解码器只转码 ≥0x80 字节（\r 原样
	// 透传）：归一化 CRLF→LF 后再做精确匹配，保持两平台的严格意图。
	gotStdout := strings.ReplaceAll(out["stdout"], "\r\n", "\n")
	if gotStdout != "integration-hello\n" {
		t.Fatalf("streamed stdout = %q, want %q", out["stdout"], "integration-hello\n")
	}
	if out["stderr"] != "" {
		t.Fatalf("streamed stderr = %q, want 空", out["stderr"])
	}

	// 收尾：客户端半关闭 → relay 透传 NORMAL → agent 结束服务；client 读侧
	// 必须以 io.EOF（而非 CloseError）终止。
	assertNormalClose(t, ch)

	// 最后一条通道收尾后 attach 集合清空（detach 事件落到 agent）。
	waitAgentCount(t, a, 0)
}

// TestIntegrationFileRoundtripAndDetach 文件工具真实读回 + detach 计数：
// 同一通道上 initialize → file_write（base64）→ file_read，读回内容必须
// 与原 base64 一致；随后关闭通道，agent 的 AttachedCount 回到 0。
func TestIntegrationFileRoundtripAndDetach(t *testing.T) {
	r := startRelay(t, nil)
	a := startIntegrationAgent(t, r)

	client := dialClient(t, r)
	ch, err := client.OpenChannel([]byte(`{"type":"exec","target":"` + testMachineName + `"}`))
	if err != nil {
		t.Fatalf("OpenChannel: %v", err)
	}
	waitAgentCount(t, a, 1)

	path := filepath.Join(t.TempDir(), "integration-roundtrip.txt")
	content := []byte("file-roundtrip 集成内容\n")
	want := base64.StdEncoding.EncodeToString(content)

	c := dialMCP(t, ch)
	c.initialize(1, "agent")

	c.send(2, "tools/call", map[string]any{
		"name": "file_write",
		"arguments": map[string]any{
			"path": path,
			"data": want,
		},
	})
	resp := c.awaitResponse(2, map[string]string{})
	result, ok := resp["result"].(map[string]any)
	if !ok {
		t.Fatalf("file_write 响应缺少 result: %v", resp)
	}
	if n, _ := result["written"].(float64); int(n) != len(content) {
		t.Fatalf("file_write.written = %v, want %d", result["written"], len(content))
	}

	c.send(3, "tools/call", map[string]any{
		"name":      "file_read",
		"arguments": map[string]any{"path": path},
	})
	resp = c.awaitResponse(3, map[string]string{})
	result, ok = resp["result"].(map[string]any)
	if !ok {
		t.Fatalf("file_read 响应缺少 result: %v", resp)
	}
	if got, _ := result["data"].(string); got != want {
		t.Fatalf("file_read.data 与写入内容不一致（base64）")
	}

	assertNormalClose(t, ch)
	waitAgentCount(t, a, 0) // 最后一条通道关闭 → detach
}
