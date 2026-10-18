package execengine

import (
	"context"
	"encoding/json"
	"io"
	"testing"
)

// TestExecTimeoutMsOverflow 回归：timeoutMs 乘 time.Millisecond 会溢出为负数，
// AfterFunc 立即触发，合法命令被误报超时。超大值必须在启动前以 -32602 拒绝。
// 便携（无平台标签）：unix/windows 两个实现都必须成立；参数校验发生在启动前，
// 命令内容不影响结果。
func TestExecTimeoutMsOverflow(t *testing.T) {
	args, _ := json.Marshal(map[string]any{"command": "true", "timeoutMs": int64(1) << 43})
	e := &engine{w: &ndjsonWriter{w: io.Discard}, opts: DefaultOptions().withDefaults()}
	_, rerr := e.execTool(context.Background(), args)
	if rerr == nil || rerr.Code != -32602 {
		t.Fatalf("溢出 timeoutMs 应 -32602: %v", rerr)
	}
}
