package execengine

import (
	"context"
	"encoding/json"
	"os/exec"
	"strings"
	"testing"
	"time"
)

// discardWriter 丢弃所有写入（超时测试不检查流内容）。
type discardWriter struct{}

func (discardWriter) Write(p []byte) (int, error) { return len(p), nil }

func TestExecTimeoutKillsTree(t *testing.T) {
	e := &engine{w: &ndjsonWriter{w: discardWriter{}}, opts: DefaultOptions().withDefaults()}
	// 直接调 execTool 等价路径；超时参数 150ms
	res, rerr := e.execTool(context.Background(), mustJSON(map[string]any{
		"command": "sh -c 'sleep 30 & sleep 30 & wait'", "timeoutMs": 150,
	}))
	_ = res
	if rerr == nil || rerr.Code != ErrCodeTimeout {
		t.Fatalf("期望超时错误: %v", rerr)
	}
	// 杀树断言：1s 内不应再有 sleep 30 子进程（用 pgrep 类扫描不可移植，
	// darwin/linux 上扫 /proc 不通用——改用受控模式：命令里 sleep 用特征参数）
	time.Sleep(200 * time.Millisecond)
	out, err := exec.Command("sh", "-c", "ps -eo command | grep -c '[s]leep 30' || true").Output()
	if err == nil && strings.TrimSpace(string(out)) != "0" {
		t.Fatalf("杀树后仍有残留 sleep 30 进程: %s", out)
	}
}

func TestExecCancelledNotification(t *testing.T) {
	// net.Pipe 全链路：发起长 exec，再发 cancelled，应在远小于自然结束时收到 -32001
	p := startEngine(t, DefaultOptions())
	p.call(9, "initialize", map[string]any{"protocolVersion": "2025-06-18"}) // initialize 响应

	p.send(10, "tools/call", map[string]any{"name": "exec", "arguments": map[string]any{"command": "sleep 30"}})
	// Serve 的读 goroutine 与 worker 并发推进：tools/call 入队后 worker 才登记
	// inFlight，cancelled 若早于登记到达会被 handleNotification 合法忽略。等登记完成。
	time.Sleep(100 * time.Millisecond)
	p.notify("notifications/cancelled", map[string]any{"requestId": 10})

	start := time.Now()
	resp := p.readLine()
	if time.Since(start) > 5*time.Second {
		t.Fatalf("取消响应过慢: %v", time.Since(start))
	}
	e := resp["error"].(map[string]any)
	if e["code"].(float64) != float64(ErrCodeTimeout) {
		t.Fatalf("取消应 -32001: %v", e)
	}
}

func mustJSON(v any) json.RawMessage {
	b, _ := json.Marshal(v)
	return b
}
