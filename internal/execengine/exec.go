package execengine

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"sync"
	"sync/atomic"
	"time"
)

func init() {
	registerTool("exec", "执行命令（shell 语义，流式输出）",
		json.RawMessage(`{"type":"object","required":["command"],"properties":{"command":{"type":"string"},"args":{"type":"array","items":{"type":"string"}},"cwd":{"type":"string"},"env":{"type":"object"},"timeoutMs":{"type":"integer"}}}`),
		func(e *engine, ctx context.Context, args json.RawMessage) (any, *rpcError) {
			return e.execTool(ctx, args)
		})
}

type execParams struct {
	Command   string            `json:"command"`
	Args      []string          `json:"args"`
	Cwd       string            `json:"cwd"`
	Env       map[string]string `json:"env"`
	TimeoutMs int64             `json:"timeoutMs"`
}

// outputBudget stdout+stderr 合并转发预算（spec §4.3）。
type outputBudget struct {
	mu        sync.Mutex
	remain    int64
	truncated bool
}

func newOutputBudget(n int64) *outputBudget { return &outputBudget{remain: n} }

// take 申请 n 字节；返回可发字节数（超限后返回 0 且永久 truncated）。
func (b *outputBudget) take(n int) int {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.truncated || b.remain <= 0 {
		b.truncated = true
		return 0
	}
	if int64(n) <= b.remain {
		b.remain -= int64(n)
		return n
	}
	send := int(b.remain)
	b.remain = 0
	b.truncated = true
	return send
}

func (b *outputBudget) wasTruncated() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.truncated
}

// execResult tools/call 的最终 response（protocol.md §10.1）。
type execResult struct {
	ExitCode  int  `json:"exitCode"`
	Truncated bool `json:"truncated"`
}

// copyStream 读 r 直到 EOF：预算内发通知，超限只排空。
func (e *engine) copyStream(r io.Reader, method string) {
	dec := newOutputDecoder(r)
	buf := make([]byte, e.opts.ReadChunk)
	for {
		n, err := dec.Read(buf)
		if n > 0 {
			if send := e.budget.take(n); send > 0 {
				e.w.send(rpcNotification{
					JSONRPC: "2.0", Method: method,
					Params: map[string]string{"data": base64.StdEncoding.EncodeToString(buf[:send])},
				})
			}
		}
		if err != nil {
			return
		}
	}
}

// waitExecResult 汇总 Wait 结果。OS 级等待失败时 ProcessState 为 nil——
// 必须先判空再解引用（exitCodeOf 会访问 ps.Sys()，nil 会 panic）。
func waitExecResult(ps *os.ProcessState, werr error, truncated bool) (execResult, *rpcError) {
	if ps == nil {
		msg := "等待进程失败"
		if werr != nil {
			msg += ": " + werr.Error()
		}
		return execResult{}, &rpcError{Code: -32003, Message: msg}
	}
	return execResult{ExitCode: exitCodeOf(ps), Truncated: truncated}, nil
}

// execTool 命令执行主体：spawn/pipe/流式转发；超时或取消时杀整棵进程树并
// 返回 -32001（已流出的通知仍保留在线上）。
func (e *engine) execTool(ctx context.Context, args json.RawMessage) (any, *rpcError) {
	var p execParams
	if err := json.Unmarshal(args, &p); err != nil || p.Command == "" {
		return nil, &rpcError{Code: -32602, Message: "command 必填"}
	}
	if p.Cwd != "" {
		if st, err := os.Stat(p.Cwd); err != nil || !st.IsDir() {
			return nil, &rpcError{Code: -32602, Message: "cwd 不存在或非目录: " + p.Cwd}
		}
	}
	cmd := newShellCommand(buildCmdline(p.Command, p.Args))
	cmd.Dir = p.Cwd
	cmd.Env = os.Environ()
	for k, v := range p.Env {
		cmd.Env = append(cmd.Env, k+"="+v) // 叠加：同键后者覆盖前者（exec 实现语义）
	}
	stdout, err1 := cmd.StdoutPipe()
	stderr, err2 := cmd.StderrPipe()
	if err1 != nil || err2 != nil {
		return nil, &rpcError{Code: -32003, Message: "管道创建失败"}
	}
	if err := startExec(cmd); err != nil {
		return nil, &rpcError{Code: -32003, Message: "启动失败: " + err.Error()}
	}
	e.budget = newOutputBudget(e.opts.MaxOutputBytes)
	// 超时与取消共用同一条杀树路径（进程组 SIGKILL）。timer 回调置 timedOut
	// 并杀树；取消 watcher 置 cancelled 并同样杀树。边界上两位可能同时为真，
	// 最终消息归属由下方判定顺序决定（timedOut 先查，优先报超时）。
	var timedOut, cancelled atomic.Bool
	var timer *time.Timer
	if p.TimeoutMs > 0 {
		timer = time.AfterFunc(time.Duration(p.TimeoutMs)*time.Millisecond, func() {
			timedOut.Store(true)
			killTree(cmd.Process.Pid)
		})
	}
	// 观察取消（notifications/cancelled → cctx cancel）：与超时同路径杀树。
	watchCancel := make(chan struct{})
	go func() {
		select {
		case <-ctx.Done():
			if !timedOut.Load() {
				cancelled.Store(true) // 超时优先：仅在 timer 未置位时标记取消
			}
			killTree(cmd.Process.Pid)
		case <-watchCancel:
		}
	}()
	done := make(chan struct{}, 2)
	go func() { e.copyStream(stdout, "ada/stdout"); done <- struct{}{} }()
	go func() { e.copyStream(stderr, "ada/stderr"); done <- struct{}{} }()
	<-done
	<-done
	if timer != nil {
		timer.Stop()
	}
	// 自然结束：关 watcher 防晚到取消误杀（进程已死，killTree 无害，仅状态归属）。
	close(watchCancel)
	werr := cmd.Wait()
	afterWait(cmd) // 平台收尾：windows 关闭作业句柄（kill-on-close 清理遗留后代）
	if timedOut.Load() {
		return nil, &rpcError{Code: ErrCodeTimeout, Message: fmt.Sprintf("exec 超时（%d ms），进程树已终止", p.TimeoutMs)}
	}
	if cancelled.Load() {
		return nil, &rpcError{Code: ErrCodeTimeout, Message: "exec 已取消，进程树已终止"}
	}
	res, rerr := waitExecResult(cmd.ProcessState, werr, e.budget.wasTruncated())
	if rerr != nil {
		return nil, rerr
	}
	return res, nil
}
