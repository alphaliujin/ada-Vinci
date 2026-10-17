//go:build unix

package execengine

import (
	"context"
	"encoding/json"
	"os/exec"
	"strings"
	"sync"
	"testing"
)

// recordingWriter 捕获通知，供断言流式线格式。
type recordingWriter struct {
	mu    sync.Mutex
	lines []string
}

func (w *recordingWriter) Write(p []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.lines = append(w.lines, string(p))
	return len(p), nil
}

func runExec(t *testing.T, opts Options, args map[string]any) (map[string]any, *rpcError, []string) {
	t.Helper()
	rec := &recordingWriter{}
	w := &ndjsonWriter{w: rec}
	e := &engine{w: w, opts: opts.withDefaults()}
	toolsMu.RLock()
	te := toolsReg["exec"]
	toolsMu.RUnlock()
	b, _ := json.Marshal(args)
	res, rerr := te.h(e, context.Background(), b)
	var m map[string]any
	if res != nil {
		// 结果经一次 JSON 往返，模拟 tools/call 线上视图（同 tools_file_test 的 callTool）。
		raw, err := json.Marshal(res)
		if err != nil {
			t.Fatalf("exec 结果无法序列化: %v", err)
		}
		if err := json.Unmarshal(raw, &m); err != nil {
			t.Fatalf("exec 结果非对象: %v", err)
		}
	}
	rec.mu.Lock()
	defer rec.mu.Unlock()
	return m, rerr, append([]string(nil), rec.lines...)
}

func TestExecEcho(t *testing.T) {
	m, rerr, lines := runExec(t, DefaultOptions(), map[string]any{"command": "echo", "args": []string{"hello"}})
	if rerr != nil {
		t.Fatal(rerr)
	}
	if m["exitCode"].(float64) != 0 || m["truncated"] != false {
		t.Fatalf("result: %v", m)
	}
	joined := strings.Join(lines, "\n")
	if !strings.Contains(joined, `"ada/stdout"`) {
		t.Fatalf("应有 stdout 通知: %v", lines)
	}
	// 通知参数是 base64 的 "hello\n"
	if !strings.Contains(joined, `"data":"aGVsbG8K"`) {
		t.Fatalf("stdout 数据应含 hello\\n 的 base64: %v", lines)
	}
}

func TestExecExitCode(t *testing.T) {
	m, _, _ := runExec(t, DefaultOptions(), map[string]any{"command": "sh -c 'exit 7'"})
	if m["exitCode"].(float64) != 7 {
		t.Fatalf("exitCode: %v", m)
	}
}

func TestExecSignalExit(t *testing.T) {
	// 自己杀自己：sh 收 SIGTERM → exitCode = -15
	m, _, _ := runExec(t, DefaultOptions(), map[string]any{"command": "sh -c 'kill -TERM $$'"})
	if m["exitCode"].(float64) != -15 {
		t.Fatalf("信号致死应 -signum: %v", m)
	}
}

func TestExecStderrStream(t *testing.T) {
	_, rerr, lines := runExec(t, DefaultOptions(), map[string]any{"command": "sh -c 'echo err 1>&2'"})
	if rerr != nil {
		t.Fatal(rerr)
	}
	joined := strings.Join(lines, "\n")
	if !strings.Contains(joined, `"ada/stderr"`) {
		t.Fatalf("应有 stderr 通知: %v", lines)
	}
}

func TestExecEnvOverlay(t *testing.T) {
	_, rerr, lines := runExec(t, DefaultOptions(), map[string]any{
		"command": "sh -c 'echo $ADA_TEST_VAR'",
		"env":     map[string]string{"ADA_TEST_VAR": "overlay-works"},
	})
	if rerr != nil {
		t.Fatal(rerr)
	}
	// stdout 通知应含 base64("overlay-works\n")：env 叠加生效。
	joined := strings.Join(lines, "\n")
	if !strings.Contains(joined, `"data":"b3ZlcmxheS13b3Jrcwo="`) {
		t.Fatalf("env 叠加值应经 stdout 流出: %v", lines)
	}
}

func TestExecCwd(t *testing.T) {
	dir := t.TempDir()
	m, rerr, _ := runExec(t, DefaultOptions(), map[string]any{"command": "pwd", "cwd": dir})
	if rerr != nil {
		t.Fatal(rerr)
	}
	if m["exitCode"].(float64) != 0 {
		t.Fatalf("exitCode: %v", m)
	}
	// 内容断言走集成；这里验证 cwd 不存在时报参数错
	_, rerr2, _ := runExec(t, DefaultOptions(), map[string]any{"command": "pwd", "cwd": "/definitely/not/exist"})
	if rerr2 == nil || rerr2.Code != -32602 {
		t.Fatalf("坏 cwd 应 -32602: %v", rerr2)
	}
}

func TestExecArgsQuoting(t *testing.T) {
	// echo 一个带空格的参数：args 转义后应作为单参数
	_, rerr, lines := runExec(t, DefaultOptions(), map[string]any{
		"command": "echo", "args": []string{"a b"},
	})
	if rerr != nil {
		t.Fatal(rerr)
	}
	joined := strings.Join(lines, "\n")
	if !strings.Contains(joined, `"data":"YSBiCg=="`) { // base64("a b\n")
		t.Fatalf("args 应整体转义: %v", lines)
	}
}

func TestWaitExecResultNilProcessState(t *testing.T) {
	// OS 级 Wait 失败时 ProcessState 为 nil；必须先判空返回 -32003，而非解引用 panic。
	cmd := &exec.Cmd{}
	werr := cmd.Wait() // "exec: not started"，ProcessState 保持 nil
	if cmd.ProcessState != nil {
		t.Fatalf("前置条件失败: ProcessState 应为 nil")
	}
	_, rerr := waitExecResult(cmd.ProcessState, werr, false)
	if rerr == nil || rerr.Code != -32003 {
		t.Fatalf("nil ProcessState 应 -32003: %v", rerr)
	}
	if !strings.Contains(rerr.Message, werr.Error()) {
		t.Fatalf("错误信息应含 wait 错误文本 %q: %v", werr.Error(), rerr)
	}
}
