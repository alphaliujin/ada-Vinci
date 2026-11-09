//go:build interop && darwin

package main

// Go relay ↔ Swift agent：构建 Swift 包、拉起 agent-mac-cli 子进程，
// 用现有 Go MCP 客户端黑盒断言 exec/文件/转发/超时。
// 运行：go test -tags interop ./relay -run TestSwiftInterop -v

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

var swiftBuildOnce sync.Once
var swiftAgentPath string
var swiftBuildErr error
var swiftMissing bool

// buildSwiftAgent 构建一次 agent-mac-cli 可执行文件。
// swift 工具链缺失时跳过（macOS CI 之外的环境）；构建失败是真实缺陷，直接失败。
func buildSwiftAgent(t *testing.T) string {
	t.Helper()
	swiftBuildOnce.Do(func() {
		swift, err := exec.LookPath("swift")
		if err != nil {
			swiftMissing = true
			swiftBuildErr = fmt.Errorf("swift 不可用: %w", err)
			return
		}
		root := repoRoot(t)
		build := exec.Command(swift, "build", "--package-path", filepath.Join(root, "AdaCore"),
			"-c", "debug", "--product", "agent-mac-cli")
		build.Dir = root
		if out, err := build.CombinedOutput(); err != nil {
			swiftBuildErr = fmt.Errorf("swift build 失败: %v\n%s", err, out)
			return
		}
		show := exec.Command(swift, "build", "--package-path", filepath.Join(root, "AdaCore"),
			"-c", "debug", "--show-bin-path")
		out, err := show.Output()
		if err != nil {
			swiftBuildErr = fmt.Errorf("swift build --show-bin-path 失败: %w", err)
			return
		}
		swiftAgentPath = filepath.Join(strings.TrimSpace(string(out)), "agent-mac-cli")
	})
	if swiftMissing {
		t.Skipf("跳过互操作测试: %v", swiftBuildErr)
	}
	if swiftBuildErr != nil {
		t.Fatal(swiftBuildErr)
	}
	return swiftAgentPath
}

func repoRoot(t *testing.T) string {
	t.Helper()
	dir, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	for {
		if _, err := os.Stat(filepath.Join(dir, "go.mod")); err == nil {
			return dir
		}
		next := filepath.Dir(dir)
		if next == dir {
			t.Fatal("找不到 go.mod")
		}
		dir = next
	}
}

// startSwiftAgent 拉起真 agent-mac-cli 子进程并等到 relay 注册表出现该机器。
func startSwiftAgent(t *testing.T, r *testRelay) {
	t.Helper()
	path := buildSwiftAgent(t)
	cmd := exec.Command(path)
	cmd.Env = append(os.Environ(),
		"ADA_RELAY_URL="+r.wsURL,
		"ADA_TOKEN="+testMachineToken,
		"ADA_NAME="+testMachineName,
	)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		t.Fatalf("启动 Swift agent: %v", err)
	}
	t.Cleanup(func() {
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
	})
	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		if m := r.srv.reg.Machine(testMachineName); m != nil {
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	t.Fatal("Swift agent 未在期限内注册")
}

// awaitResponseAllowError 读取响应，允许 error 字段（超时用例需要）。
func awaitResponseAllowError(t *testing.T, m *mcpConn, id int, out map[string]string) map[string]any {
	t.Helper()
	timeout := time.After(10 * time.Second)
	for {
		select {
		case msg, ok := <-m.msgs:
			if !ok {
				t.Fatalf("等待响应 id=%d 前通道终结", id)
			}
			if msg["id"] == nil {
				m.collectNotification(msg, out)
				continue
			}
			got, ok := msg["id"].(float64)
			if !ok {
				t.Fatalf("响应 id 非数字: %v", msg)
			}
			if int(got) == id {
				return msg
			}
		case <-timeout:
			t.Fatalf("等待响应 id=%d 超时", id)
		}
	}
}

func TestSwiftInterop(t *testing.T) {
	r := startRelay(t, nil)
	startSwiftAgent(t, r)

	client := dialClient(t, r)
	ch, err := client.OpenChannel([]byte(`{"type":"exec","target":"` + testMachineName + `"}`))
	if err != nil {
		t.Fatal(err)
	}
	m := dialMCP(t, ch)
	m.initialize(1, "agent-mac")

	// exec：中文 + 退出码 + 流式输出
	m.send(2, "tools/call", map[string]any{
		"name":      "exec",
		"arguments": map[string]any{"command": "printf", "args": []string{"中文测试"}},
	})
	out := map[string]string{}
	resp := m.awaitResponse(2, out)
	result, ok := resp["result"].(map[string]any)
	if !ok {
		t.Fatalf("exec 响应缺少 result: %v", resp)
	}
	if code, ok := result["exitCode"].(float64); !ok || code != 0 {
		t.Fatalf("exec exitCode = %v (%T), want 0", result["exitCode"], result["exitCode"])
	}
	if truncated, ok := result["truncated"].(bool); !ok || truncated {
		t.Fatalf("exec truncated = %v (%T), want false", result["truncated"], result["truncated"])
	}
	if out["stdout"] != "中文测试" {
		t.Fatalf("streamed stdout = %q, want %q", out["stdout"], "中文测试")
	}

	// 文件往返
	path := filepath.Join(t.TempDir(), "ada-interop.txt")
	payload := []byte("interop-文件")
	b64 := base64.StdEncoding.EncodeToString(payload)
	m.send(3, "tools/call", map[string]any{
		"name": "file_write", "arguments": map[string]any{"path": path, "data": b64},
	})
	writeResp := m.awaitResponse(3, map[string]string{})
	writeResult, ok := writeResp["result"].(map[string]any)
	if !ok {
		t.Fatalf("file_write 响应缺少 result: %v", writeResp)
	}
	if written, ok := writeResult["written"].(float64); !ok || int(written) != len(payload) {
		t.Fatalf("file_write.written = %v (%T), want %d", writeResult["written"], writeResult["written"], len(payload))
	}
	m.send(4, "tools/call", map[string]any{
		"name": "file_read", "arguments": map[string]any{"path": path},
	})
	readResp := m.awaitResponse(4, map[string]string{})
	readResult, ok := readResp["result"].(map[string]any)
	if !ok {
		t.Fatalf("file_read 响应缺少 result: %v", readResp)
	}
	if readResult["data"] != b64 {
		t.Fatalf("file_read data = %v, want %q", readResult["data"], b64)
	}

	// 大输出（> 256 KiB 初始窗口，验证双向流控）
	m.send(5, "tools/call", map[string]any{
		"name":      "exec",
		"arguments": map[string]any{"command": "sh", "args": []string{"-c", "yes A | head -c 1048576"}},
	})
	bigOut := map[string]string{}
	bigResp := m.awaitResponse(5, bigOut)
	bigResult, ok := bigResp["result"].(map[string]any)
	if !ok {
		t.Fatalf("大输出响应缺少 result: %v", bigResp)
	}
	if code, ok := bigResult["exitCode"].(float64); !ok || code != 0 {
		t.Fatalf("大输出 exitCode = %v (%T), want 0", bigResult["exitCode"], bigResult["exitCode"])
	}
	if len(bigOut["stdout"]) != 1<<20 {
		t.Fatalf("大输出长度 = %d, want %d", len(bigOut["stdout"]), 1<<20)
	}

	// tcp-forward
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		buf := make([]byte, 1024)
		n, _ := c.Read(buf)
		_, _ = c.Write(buf[:n])
	}()
	fwdOpen, _ := json.Marshal(map[string]string{
		"type": "tcp-forward", "target": testMachineName, "dialAddr": ln.Addr().String(),
	})
	fwd, err := client.OpenChannel(fwdOpen)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := fwd.Write([]byte("ping")); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 4)
	// io.ReadFull 无截止时间：放到独立 goroutine，5s 内未完成即失败，避免测试挂死。
	type readOutcome struct {
		n   int
		err error
	}
	readDone := make(chan readOutcome, 1)
	go func() {
		n, err := io.ReadFull(fwd, buf)
		readDone <- readOutcome{n, err}
	}()
	select {
	case ro := <-readDone:
		if ro.err != nil {
			t.Fatalf("转发读: %v", ro.err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("转发读超时（5s）")
	}
	if string(buf) != "ping" {
		t.Fatalf("转发回显 = %q", buf)
	}
	_ = fwd.Close()

	// 超时杀树
	m.send(6, "tools/call", map[string]any{
		"name": "exec",
		"arguments": map[string]any{
			"command": "sh", "args": []string{"-c", "sleep 30783 & wait"}, "timeoutMs": 300,
		},
	})
	timeoutResp := awaitResponseAllowError(t, m, 6, map[string]string{})
	errObj, ok := timeoutResp["error"].(map[string]any)
	if !ok {
		t.Fatalf("超时响应缺少 error: %v", timeoutResp)
	}
	if code, _ := errObj["code"].(float64); code != -32001 {
		t.Fatalf("超时错误 = %v", errObj)
	}
	time.Sleep(300 * time.Millisecond)
	if ps, _ := exec.Command("ps", "-eo", "pid=,command=").Output(); strings.Contains(string(ps), "sleep 30783") {
		t.Fatalf("超时后残留子进程")
	}

	// 收尾：客户端关闭 exec 通道 → Swift agent 一侧优雅结束。
	_ = ch.Close()
}
