//go:build windows

package execengine

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"sync"
	"testing"
	"time"
)

// winRecorder 捕获流式通知行。unix 侧 recordingWriter 在 unix-tagged 文件里，
// windows 构建需自带等价辅助。
type winRecorder struct {
	mu    sync.Mutex
	lines []string
}

func (w *winRecorder) Write(p []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.lines = append(w.lines, string(p))
	return len(p), nil
}

// streamBytes 解码指定 method 的所有通知并按序拼接。
func (w *winRecorder) streamBytes(t *testing.T, method string) []byte {
	t.Helper()
	w.mu.Lock()
	defer w.mu.Unlock()
	var out []byte
	for _, l := range w.lines {
		var n struct {
			Method string `json:"method"`
			Params struct {
				Data string `json:"data"`
			} `json:"params"`
		}
		if err := json.Unmarshal([]byte(l), &n); err != nil {
			t.Fatalf("解析通知行失败: %v\n行: %s", err, l)
		}
		if n.Method != method {
			continue
		}
		raw, err := base64.StdEncoding.DecodeString(n.Params.Data)
		if err != nil {
			t.Fatalf("通知 data 非 base64: %v\n行: %s", err, l)
		}
		out = append(out, raw...)
	}
	return out
}

func mustJSON(v any) json.RawMessage {
	b, _ := json.Marshal(v)
	return b
}

func runExecWindows(t *testing.T, args map[string]any) (map[string]any, *rpcError, *winRecorder) {
	t.Helper()
	rec := &winRecorder{}
	e := &engine{w: &ndjsonWriter{w: rec}, opts: DefaultOptions().withDefaults()}
	res, rerr := e.execTool(context.Background(), mustJSON(args))
	var m map[string]any
	if res != nil {
		raw, err := json.Marshal(res)
		if err != nil {
			t.Fatalf("exec 结果无法序列化: %v", err)
		}
		if err := json.Unmarshal(raw, &m); err != nil {
			t.Fatalf("exec 结果非对象: %v", err)
		}
	}
	return m, rerr, rec
}

// TestExecGBKOutputWindows 不依赖主机区域设置：先 chcp 936 把控制台代码页切到
// GBK，再 echo 中文；输出经 newOutputDecoder 流式转 UTF-8。
func TestExecGBKOutputWindows(t *testing.T) {
	m, rerr, rec := runExecWindows(t, map[string]any{"command": "chcp 936 >nul & echo 中文测试"})
	if rerr != nil {
		t.Fatal(rerr)
	}
	if m["exitCode"].(float64) != 0 {
		t.Fatalf("res: %v", m)
	}
	if got := string(rec.streamBytes(t, "ada/stdout")); !strings.Contains(got, "中文测试") {
		t.Fatalf("GBK 应转 UTF-8: %q", got)
	}
}

// TestHelperProcessWindows 仅作子进程辅助：被 TestExecArgsWithSpaceWindows 以
// ADA_EXEC_HELPER=1 调起时回显 argv 后退出（-test.run 只选中它本身）。
func TestHelperProcessWindows(t *testing.T) {
	if os.Getenv("ADA_EXEC_HELPER") != "1" {
		return
	}
	fmt.Printf("ARGV=%s\n", strings.Join(os.Args, "|"))
	os.Exit(0)
}

// TestExecArgsWithSpaceWindows 端到端验证 cmdline 直控：带引号的命令路径可解析，
// 含空格的 args 作为单个 argv 到达目标程序（不被 os/exec 二次转义劈开）。
func TestExecArgsWithSpaceWindows(t *testing.T) {
	_, rerr, rec := runExecWindows(t, map[string]any{
		"command": `"` + os.Args[0] + `"`, // 带引号路径：/s 外层引号剥离规则
		"args":    []string{"-test.run=^TestHelperProcessWindows$", "--", "a b"},
		"env":     map[string]string{"ADA_EXEC_HELPER": "1"},
	})
	if rerr != nil {
		t.Fatal(rerr)
	}
	out := string(rec.streamBytes(t, "ada/stdout"))
	if !strings.Contains(out, "|a b") {
		t.Fatalf("含空格参数应整体到达子进程 argv: %q", out)
	}
}

// TestExecArgsRejectNewlinesWindows cmd.exe 按行解析，args 内的 CR/LF 无法安全
// 转义；必须在启动前以 -32602 拒绝，而不是拼进命令行。
func TestExecArgsRejectNewlinesWindows(t *testing.T) {
	_, rerr, _ := runExecWindows(t, map[string]any{
		"command": "echo",
		"args":    []string{"x\r\ny"},
	})
	if rerr == nil || rerr.Code != -32602 {
		t.Fatalf("含换行 args 应以 -32602 拒绝，得到 %v", rerr)
	}
}

// TestExecJobObjectKillsTreeWindows 超时杀树后不得残留 start /b 起的 PING.EXE。
func TestExecJobObjectKillsTreeWindows(t *testing.T) {
	_, rerr, _ := runExecWindows(t, map[string]any{
		"command": "start /b cmd /c ping -n 30 127.0.0.1 >nul", "timeoutMs": 500,
	})
	if rerr == nil || rerr.Code != ErrCodeTimeout {
		t.Fatalf("期望超时: %v", rerr)
	}
	// TerminateJobObject 是终止请求而非同步回收；短暂轮询确认内核已清退全部后代。
	deadline := time.Now().Add(3 * time.Second)
	for {
		out, _ := exec.Command("tasklist", "/FI", "IMAGENAME eq PING.EXE", "/NH").Output()
		if !strings.Contains(strings.ToUpper(string(out)), "PING.EXE") {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("杀树后仍有 PING.EXE 残留:\n%s", out)
		}
		time.Sleep(100 * time.Millisecond)
	}
}
