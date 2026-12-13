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

// outputDrainGrace 进程退出后等待流式通知排空的时限；超时视为写者被流控
// 卡死，强制半关闭通道唤醒它。
const outputDrainGrace = time.Second

func init() {
	registerTool("exec", "执行命令（shell 语义，流式输出）",
		json.RawMessage(`{"type":"object","required":["command"],"properties":{"command":{"type":"string"},"args":{"type":"array","items":{"type":"string"}},"cwd":{"type":"string"},"env":{"type":"object"},"timeoutMs":{"type":"integer"},"encoding":{"type":"string","enum":["gbk","utf8"],"default":"gbk","description":"Windows 输出编码；非 Windows 忽略"}}}`),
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
	Encoding  string            `json:"encoding"`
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

// copyStream 读 r 直到 EOF：预算内发通知，超限只排空。budget 显式传入：
// 极端情况下本 goroutine 可能比 execTool 存活更久（传输层阻塞被放弃等待），
// 不能读引擎上的共享字段，否则会扣减下一次 exec 的预算。
func (e *engine) copyStream(r io.Reader, method string, budget *outputBudget, encoding string) {
	dec := newOutputDecoder(r, encoding)
	buf := make([]byte, e.opts.ReadChunk)
	for {
		n, err := dec.Read(buf)
		if n > 0 {
			if send := budget.take(n); send > 0 {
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
	// 1<<42 ms ≈ 139 年；再大乘 time.Millisecond 会溢出为负数，AfterFunc 立即触发。
	const maxTimeoutMs = 1 << 42
	if p.TimeoutMs > maxTimeoutMs {
		return nil, &rpcError{Code: -32602, Message: "timeoutMs 过大"}
	}
	switch p.Encoding {
	case "", "gbk", "utf8":
	default:
		return nil, &rpcError{Code: -32602, Message: "encoding 必须是 gbk 或 utf8"}
	}
	line, berr := buildCmdline(p.Command, p.Args)
	if berr != nil {
		return nil, &rpcError{Code: -32602, Message: berr.Error()}
	}
	cmd := newShellCommand(line)
	cmd.Dir = p.Cwd
	cmd.Env = os.Environ()
	for k, v := range p.Env {
		cmd.Env = append(cmd.Env, k+"="+v) // 叠加：同键后者覆盖前者（exec 实现语义）
	}
	// 自建管道而不用 StdoutPipe：os/exec 的 Wait 会在进程退出后立即关闭
	// StdoutPipe 的读端，Wait 与排空并发时会截断已缓冲的输出。自建管道的
	// 读端只由本函数关闭，因此 Wait 可以尽早并发执行——后代进程继承写端、
	// 管道迟迟不见 EOF 时，进程回收也不会被读 goroutine 拖住。
	outR, outW, err := os.Pipe()
	if err != nil {
		return nil, &rpcError{Code: -32003, Message: "管道创建失败"}
	}
	errR, errW, err := os.Pipe()
	if err != nil {
		outR.Close()
		outW.Close()
		return nil, &rpcError{Code: -32003, Message: "管道创建失败"}
	}
	defer outR.Close()
	defer outW.Close()
	defer errR.Close()
	defer errW.Close()
	cmd.Stdout = outW
	cmd.Stderr = errW
	if err := startExec(cmd); err != nil {
		return nil, &rpcError{Code: -32003, Message: "启动失败: " + err.Error()}
	}
	// 子进程已继承写端；父进程关闭自己的副本，EOF 由全部写端关闭触发。
	outW.Close()
	errW.Close()
	budget := newOutputBudget(e.opts.MaxOutputBytes)
	// 超时与取消共用同一条杀树路径（进程组 SIGKILL）。timer 回调置 timedOut
	// 并杀树；取消 watcher 置 cancelled 并同样杀树。边界上两位可能同时为真，
	// 最终消息归属由下方判定顺序决定（timedOut 先查，优先报超时）。
	var timedOut, cancelled atomic.Bool
	var werr error
	waitDone := make(chan struct{})
	// killMu/reaped 封闭「Wait 已回收 PID 后，迟到的超时/取消仍向该 PID（组）
	// 发信号」的窗口：被回收的 PID 可能已被系统复用给无关进程。
	var killMu sync.Mutex
	reaped := false // 受 killMu 保护
	doKill := func() bool {
		killMu.Lock()
		defer killMu.Unlock()
		if reaped {
			return false
		}
		select {
		case <-waitDone: // 主协程尚未置 reaped，但 Wait 已返回：同样拒绝
			return false
		default:
		}
		killTree(cmd.Process.Pid)
		return true
	}
	var timer *time.Timer
	var timerDone chan struct{}
	if p.TimeoutMs > 0 {
		timerDone = make(chan struct{})
		timer = time.AfterFunc(time.Duration(p.TimeoutMs)*time.Millisecond, func() {
			if doKill() {
				timedOut.Store(true)
			}
			close(timerDone)
		})
	}
	// 观察取消（notifications/cancelled → cctx cancel）：与超时同路径杀树。
	watchCancel := make(chan struct{})
	watchDone := make(chan struct{})
	go func() {
		defer close(watchDone)
		select {
		case <-ctx.Done():
			// 进程已回收时 doKill 拒绝杀树：此刻命令已正常结束，也不标记取消。
			if doKill() && !timedOut.Load() {
				cancelled.Store(true) // 超时优先：仅在 timer 未置位时标记取消
			}
		case <-watchCancel:
		}
	}()
	done := make(chan struct{}, 2)
	allDone := make(chan struct{})
	go func() { e.copyStream(outR, "ada/stdout", budget, p.Encoding); done <- struct{}{} }()
	go func() { e.copyStream(errR, "ada/stderr", budget, p.Encoding); done <- struct{}{} }()
	go func() { <-done; <-done; close(allDone) }()
	// Wait 与排空并发：管道 EOF 先到只说明输出结束，不说明进程退出（sh 的
	// exec 优化会让目标进程直接持有管道），继续等 Wait，由仍未停机的计时器
	// 兜底；反之进程退出而其后代仍持有写端时，waitDone 让本函数照常收尾，
	// 不会被永远等不到 EOF 的读 goroutine 拖住。
	go func() {
		werr = cmd.Wait()
		close(waitDone)
	}()
	<-waitDone // 统一等进程回收；下方读取 cmd.ProcessState/werr 依赖此同步

	killMu.Lock()
	reaped = true // 此后迟到的超时/取消不再向可能被复用的 PID 发信号
	killMu.Unlock()
	close(watchCancel)
	<-watchDone // 等 watcher 退出：保证 cancelled 已定且无在途杀树
	if timer != nil && !timer.Stop() {
		<-timerDone // 回调已启动：等它跑完再读 timedOut，避免读到中间态
	}
	afterWait(cmd) // 平台收尾：windows 关闭作业句柄（kill-on-close 清理遗留后代）
	// 进程已回收，正常读端应很快到 EOF；后代仍持有写端时不会。分三步收敛：
	// 先等一个 grace；再关读端唤醒阻塞在 Read 的 goroutine；仍不收敛说明读
	// goroutine 卡在流控 Write（对端停读、发送窗口耗尽），异步半关闭通道把
	// 它唤醒（waitCredit 的唤醒条件含 sentCls）。abort 要经传输层发送 CLOSE，
	// 传输层自身阻塞时同步调用会卡死串行 worker，故放 goroutine。
	select {
	case <-allDone:
	case <-time.After(outputDrainGrace):
		outR.Close()
		errR.Close()
		select {
		case <-allDone:
		case <-time.After(outputDrainGrace):
			if e.abort != nil {
				go e.abort()
			}
			select {
			case <-allDone:
			case <-time.After(outputDrainGrace): // 传输层自身阻塞：放弃等待，goroutine 随会话关闭退出
			}
		}
	}
	if timedOut.Load() {
		return nil, &rpcError{Code: ErrCodeTimeout, Message: fmt.Sprintf("exec 超时（%d ms），进程树已终止", p.TimeoutMs)}
	}
	if cancelled.Load() {
		return nil, &rpcError{Code: ErrCodeTimeout, Message: "exec 已取消，进程树已终止"}
	}
	res, rerr := waitExecResult(cmd.ProcessState, werr, budget.wasTruncated())
	if rerr != nil {
		return nil, rerr
	}
	return res, nil
}
