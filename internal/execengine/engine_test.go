package execengine

import (
	"bufio"
	"context"
	"encoding/json"
	"net"
	"testing"
	"time"
)

// pipeServer 起 Serve 并返回客户端侧读写 + 逐行读取器。
type pipeClient struct {
	c net.Conn
	r *bufio.Reader
	t *testing.T
}

func startEngine(t *testing.T, opts Options) *pipeClient {
	t.Helper()
	c, s := net.Pipe()
	go func() { _ = Serve(context.Background(), s, opts) }()
	t.Cleanup(func() { c.Close() })
	return &pipeClient{c: c, r: bufio.NewReader(c), t: t}
}

// call 发一条请求并等一条响应（id 匹配）。
func (p *pipeClient) call(id int, method string, params any) map[string]any {
	p.t.Helper()
	b, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": id, "method": method, "params": params})
	p.c.Write(append(b, '\n'))
	return p.readLine()
}

// send 只写请求、不读响应（TestRequestsSerialized 用：后台连发两条，
// 响应统一由主 goroutine 按序读——共享 bufio.Reader 不可并发读）。
func (p *pipeClient) send(id int, method string, params any) {
	b, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": id, "method": method, "params": params})
	p.c.Write(append(b, '\n'))
}

func (p *pipeClient) notify(method string, params any) {
	p.t.Helper()
	b, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "method": method, "params": params})
	p.c.Write(append(b, '\n'))
}

func (p *pipeClient) readLine() map[string]any {
	p.t.Helper()
	p.c.SetReadDeadline(time.Now().Add(5 * time.Second))
	line, err := p.r.ReadBytes('\n')
	if err != nil {
		p.t.Fatalf("读行失败: %v", err)
	}
	var m map[string]any
	if err := json.Unmarshal(line, &m); err != nil {
		p.t.Fatalf("非 JSON 行: %q", line)
	}
	return m
}

func TestInitialize(t *testing.T) {
	p := startEngine(t, DefaultOptions())
	resp := p.call(1, "initialize", map[string]any{
		"protocolVersion": "2025-06-18",
		"clientInfo":      map[string]any{"name": "test", "version": "0"},
	})
	if resp["id"].(float64) != 1 {
		t.Fatalf("id 回显错误: %v", resp["id"])
	}
	res := resp["result"].(map[string]any)
	if res["protocolVersion"] != "2025-06-18" {
		t.Fatalf("protocolVersion: %v", res["protocolVersion"])
	}
	si := res["serverInfo"].(map[string]any)
	if si["name"] != "ada-agent" {
		t.Fatalf("serverInfo: %v", si)
	}
}

func TestPing(t *testing.T) {
	p := startEngine(t, DefaultOptions())
	resp := p.call(2, "ping", nil)
	if _, ok := resp["result"]; !ok {
		t.Fatalf("ping 应有 result: %v", resp)
	}
}

func TestUnknownMethod(t *testing.T) {
	p := startEngine(t, DefaultOptions())
	resp := p.call(3, "no/such", nil)
	e := resp["error"].(map[string]any)
	if e["code"].(float64) != -32601 {
		t.Fatalf("期望 -32601: %v", e)
	}
}

func TestBadJSONLineRecovers(t *testing.T) {
	p := startEngine(t, DefaultOptions())
	p.c.Write([]byte("this is not json\n"))
	resp := p.readLine()
	e := resp["error"].(map[string]any)
	if e["code"].(float64) != -32700 {
		t.Fatalf("坏行应 -32700: %v", e)
	}
	// 引擎应继续工作
	ok := p.call(4, "ping", nil)
	if _, has := ok["result"]; !has {
		t.Fatalf("坏行后应恢复: %v", ok)
	}
}

func TestToolsCallUnknownTool(t *testing.T) {
	p := startEngine(t, DefaultOptions())
	p.call(1, "initialize", map[string]any{"protocolVersion": "2025-06-18"})
	resp := p.call(5, "tools/call", map[string]any{"name": "nope", "arguments": map[string]any{}})
	e := resp["error"].(map[string]any)
	if e["code"].(float64) != -32602 {
		t.Fatalf("未知工具应 -32602: %v", e)
	}
}

func TestRequestsSerialized(t *testing.T) {
	p := startEngine(t, DefaultOptions())
	p.call(1, "initialize", map[string]any{"protocolVersion": "2025-06-18"})
	// 慢工具：注册临时工具（测试内注册，结束后无法反注册——测试进程隔离，可接受）
	registerTool("slow", "慢工具", []byte(`{"type":"object"}`), func(e *engine, ctx context.Context, args json.RawMessage) (any, *rpcError) {
		time.Sleep(150 * time.Millisecond)
		return map[string]any{"done": true}, nil
	})
	go func() {
		p.send(2, "tools/call", map[string]any{"name": "slow"})
		p.send(3, "tools/call", map[string]any{"name": "slow"})
	}()
	first := p.readLine()
	if first["id"].(float64) != 2 {
		t.Fatalf("响应应按序: 先 id=2, got %v", first["id"])
	}
	second := p.readLine()
	if second["id"].(float64) != 3 {
		t.Fatalf("响应应按序: 后 id=3, got %v", second["id"])
	}
}
