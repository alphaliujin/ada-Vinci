package execengine

import (
	"os/exec"
	"strings"
	"testing"
)

// TestWaitExecResultNilProcessState 平台无关：Go 在 Windows/Linux/darwin 上
// 对未启动 Cmd 的 Wait 都返回错误且 ProcessState 为 nil。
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
