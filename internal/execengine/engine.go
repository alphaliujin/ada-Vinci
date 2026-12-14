package execengine

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"sync"
	"sync/atomic"
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
)

// Options execengine 行为参数（测试注入小限额/假采集器）。
type Options struct {
	MaxOutputBytes int64        // stdout+stderr 合并预算，0 = 16 MiB
	ReadChunk      int          // 流式读块，0 = 16 KiB
	Collector      SysCollector // 进程/系统工具采集器，nil = 真实实现（Task 12）

	// ResponseDrainTimeout 是 Serve 收尾等待 worker 完成响应写入的上限。
	// 对端只发请求不读响应时，响应写会卡在流控上；超时后异步 abort 通道，
	// 避免 worker/通道/响应缓冲永久滞留。0 = 30 秒。
	ResponseDrainTimeout time.Duration

	// keepAwake 是进程级 system_keep_awake 控制器；生产默认共享同一实例，
	// 仅包内测试可通过此字段注入假后端。
	keepAwake *keepAwakeController
}

// DefaultOptions 全部取缺省值的 Options。
func DefaultOptions() Options { return Options{} }

func (o Options) withDefaults() Options {
	if o.MaxOutputBytes <= 0 {
		o.MaxOutputBytes = 16 << 20
	}
	if o.ReadChunk <= 0 {
		o.ReadChunk = 16 << 10
	}
	if o.ResponseDrainTimeout <= 0 {
		o.ResponseDrainTimeout = 30 * time.Second
	}
	if o.keepAwake == nil {
		o.keepAwake = defaultKeepAwake
	}
	return o
}

// toolHandler 工具处理函数；e 提供 writer/opts 等引擎上下文，结果直接作为
// tools/call 的 result 序列化（protocol.md §10.1 契约对象，非 MCP content 格式）。
type toolHandler func(e *engine, ctx context.Context, args json.RawMessage) (any, *rpcError)

type toolEntry struct {
	desc   string
	schema json.RawMessage
	h      toolHandler
}

var (
	toolsMu    sync.RWMutex
	toolsReg   = map[string]toolEntry{}
	toolsOrder []string
)

// registerTool 注册工具（重名覆盖，保持首次注册顺序）。各 tools_*.go 的 init() 调用。
func registerTool(name, desc string, schema json.RawMessage, h toolHandler) {
	toolsMu.Lock()
	defer toolsMu.Unlock()
	if _, dup := toolsReg[name]; !dup {
		toolsOrder = append(toolsOrder, name)
	}
	toolsReg[name] = toolEntry{desc: desc, schema: schema, h: h}
}

// Tools 已注册工具名（固定注册序）。
func Tools() []string {
	toolsMu.RLock()
	defer toolsMu.RUnlock()
	return append([]string(nil), toolsOrder...)
}

const (
	maxQueuedRequests = 64
	// maxQueuedBytes 限制排队请求的总参数体积：单条请求最大 MaxLineBytes，
	// 只按条数限流会让一条通道被 64 条大请求放大到 GiB 级内存。
	maxQueuedBytes          = MaxLineBytes + 8<<20
	maxPendingDirectReplies = 256
)

// Serve 串行执行 tools/call；其余请求与取消通知由读循环即时处理。
func Serve(ctx context.Context, rw io.ReadWriter, opts Options) error {
	opts = opts.withDefaults()
	abort := func() {}
	if cr, ok := rw.(interface{ CloseReason(uint16) error }); ok {
		abort = func() { _ = cr.CloseReason(proto.CloseProtocol) }
	} else if closer, ok := rw.(io.Closer); ok {
		abort = func() { _ = closer.Close() }
	}
	e := &engine{
		w:        &ndjsonWriter{w: rw},
		opts:     opts,
		abort:    abort,
		inFlight: map[string]context.CancelFunc{},
	}
	type queuedRequest struct {
		request rpcRequest
		ctx     context.Context
		cancel  context.CancelFunc
		size    int64
	}
	reqs := make(chan queuedRequest, maxQueuedRequests)
	workerDone := make(chan struct{})
	// serveCtx 随 Serve 返回而取消：客户端断开后必须终止在途命令，
	// 否则 NoTimeouts 的 exec 会让 worker 永不返回、CLOSE 永不上送。
	serveCtx, cancelServe := context.WithCancel(ctx)
	// 直答/拒绝响应交给单一 writer goroutine 按序写出：读循环只入队、不等待，
	// 写端再慢也不会挡住取消通知的读取。队列容量给足“先批量发请求、后统一
	// 读取”的正常客户端；积压到上限才说明写端长期停滞，此时按协议错误终止。
	directReplies := make(chan func(), maxPendingDirectReplies)
	directWriteFailed := false
	go func() {
		for send := range directReplies {
			send()
		}
	}()
	writeDirect := func(send func()) error {
		select {
		case directReplies <- send:
			return nil
		default:
			directWriteFailed = true
			cancelServe()
			go abort()
			return context.DeadlineExceeded
		}
	}
	go func() {
		defer close(workerDone)
		for call := range reqs {
			e.queuedBytes.Add(-call.size)
			if serveCtx.Err() == nil {
				if call.ctx.Err() != nil {
					e.reply(call.request.ID, nil, &rpcError{Code: ErrCodeTimeout, Message: "请求已取消"})
				} else {
					e.dispatch(call.ctx, call.request)
				}
			}
			call.cancel()
			e.mu.Lock()
			delete(e.inFlight, string(call.request.ID))
			e.mu.Unlock()
		}
	}()
	// 所有退出路径统一收尾：先取消在途 exec（杀树），再关 reqs 排干队列。
	// 不在这里主动发 CLOSE：调用方（agent/route）负责以 NORMAL 关闭通道，
	// 无条件 abort 会把正常结束伪装成协议错误。
	defer func() {
		cancelServe()
		// 已排队的直答必须在返回前尽量刷出：调用方随后会以 CLOSE 半关闭通道，
		// 半关闭之后排队中的响应就再也发不出去了（如超长行后的 -32700）。
		flushed := make(chan struct{})
		select {
		case directReplies <- func() { close(flushed) }:
			select {
			case <-flushed:
			case <-time.After(outputDrainGrace):
			}
		default:
		}
		close(directReplies)
		close(reqs)
		if directWriteFailed {
			// 异常关闭也可能卡在底层写入，不能再次无限等待 worker。
			select {
			case <-workerDone:
			case <-time.After(outputDrainGrace):
			}
		} else {
			// 对端可能只发请求、不读响应：worker 会卡在流控写。有限等待后
			// 异步 CLOSE 通道（绕过流控唤醒写者），再给一个 grace 让 worker 退出。
			// 不能无条件 <-workerDone，否则通道/goroutine/响应缓冲永久泄漏。
			select {
			case <-workerDone:
			case <-time.After(opts.ResponseDrainTimeout):
				if e.abort != nil {
					go e.abort()
				}
				select {
				case <-workerDone:
				case <-time.After(outputDrainGrace):
				}
			}
		}
	}()

	sc := bufio.NewScanner(rw)
	sc.Buffer(make([]byte, 64*1024), MaxLineBytes)
	for sc.Scan() {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		line := bytes.TrimSpace(sc.Bytes())
		if len(line) == 0 {
			continue
		}
		var r rpcRequest
		if err := json.Unmarshal(line, &r); err != nil || r.JSONRPC != "2.0" || r.Method == "" {
			// 坏行只回 -32700（id null），引擎继续服务后续请求。
			if err := writeDirect(func() {
				e.reply(json.RawMessage("null"), nil, &rpcError{Code: -32700, Message: "解析失败"})
			}); err != nil {
				return err
			}
			continue
		}
		if r.isNotification() {
			e.handleNotification(r)
			continue
		}
		if r.Method != "tools/call" {
			// 只捕获直答所需的小字段：Params 可能很大，不应随排队的响应一起驻留。
			id, method := r.ID, r.Method
			if err := writeDirect(func() {
				e.dispatch(serveCtx, rpcRequest{ID: id, Method: method})
			}); err != nil {
				return err
			}
			continue
		}
		// 入队前登记取消，避免通知先于 worker 启动时丢失。
		cctx, cancel := context.WithCancel(serveCtx)
		key := string(r.ID)
		requestID := r.ID
		e.mu.Lock()
		if _, exists := e.inFlight[key]; exists {
			e.mu.Unlock()
			cancel()
			if err := writeDirect(func() {
				e.reply(requestID, nil, &rpcError{Code: -32600, Message: "重复请求 ID"})
			}); err != nil {
				return err
			}
			continue
		}
		e.inFlight[key] = cancel
		e.mu.Unlock()
		// 拒绝路径：撤销登记、取消排队上下文并回一条过载错误。
		reject := func() error {
			cancel()
			e.mu.Lock()
			delete(e.inFlight, key)
			e.mu.Unlock()
			return writeDirect(func() {
				e.reply(requestID, nil, &rpcError{Code: ErrCodeInternal, Message: "请求过多，请稍后重试"})
			})
		}
		size := int64(len(r.Params))
		if e.queuedBytes.Load()+size > maxQueuedBytes {
			if err := reject(); err != nil {
				return err
			}
			continue
		}
		e.queuedBytes.Add(size)
		select {
		case reqs <- queuedRequest{request: r, ctx: cctx, cancel: cancel, size: size}:
		default:
			e.queuedBytes.Add(-size)
			if err := reject(); err != nil {
				return err
			}
		}
	}
	if err := sc.Err(); err != nil {
		_ = writeDirect(func() {
			e.reply(json.RawMessage("null"), nil, &rpcError{Code: -32700, Message: "行超长或读取失败"})
		})
		return err
	}
	return ctx.Err() // 正常 EOF 时为 nil
}

type engine struct {
	w     *ndjsonWriter
	opts  Options
	abort func() // 超时后写者仍被流控卡死时硬关闭通道；无通道时为 no-op

	mu       sync.Mutex
	inFlight map[string]context.CancelFunc // key = 原始 id 字节串

	// queuedBytes 是排队中请求的参数总字节数：条数上限之外再加一道体积上限，
	// 避免单通道内存随“条数 × 单条上限”放大。
	queuedBytes atomic.Int64
}

func (e *engine) dispatch(ctx context.Context, r rpcRequest) {
	switch r.Method {
	case "initialize":
		e.reply(r.ID, map[string]any{
			"protocolVersion": mcpProtocolVersion,
			"capabilities":    map[string]any{"tools": map[string]any{"listChanged": false}},
			"serverInfo":      map[string]any{"name": AgentName, "version": AgentVersion},
		}, nil)
	case "ping":
		e.reply(r.ID, map[string]any{}, nil)
	case "tools/list":
		toolsMu.RLock()
		list := make([]map[string]any, 0, len(toolsOrder))
		for _, n := range toolsOrder {
			te := toolsReg[n]
			list = append(list, map[string]any{"name": n, "description": te.desc, "inputSchema": te.schema})
		}
		toolsMu.RUnlock()
		e.reply(r.ID, map[string]any{"tools": list}, nil)
	case "tools/call":
		e.toolCall(ctx, r)
	default:
		e.reply(r.ID, nil, &rpcError{Code: -32601, Message: "未知方法 " + r.Method})
	}
}

func (e *engine) reply(id json.RawMessage, result any, rerr *rpcError) {
	if err := e.w.send(rpcResponse{JSONRPC: "2.0", ID: id, Result: result, Error: rerr}); errors.Is(err, errLineTooLong) {
		// 错误响应也可能超限（如消息里带超长路径）：两种情况统一回送小体积
		// 错误，否则对端只能等到超时。
		e.w.send(rpcResponse{JSONRPC: "2.0", ID: id, Error: &rpcError{
			Code: ErrCodeInternal, Message: "响应超过单行上限，请缩小查询范围",
		}})
	}
}

func (e *engine) toolCall(ctx context.Context, r rpcRequest) {
	var p struct {
		Name      string          `json:"name"`
		Arguments json.RawMessage `json:"arguments"`
	}
	if err := json.Unmarshal(r.Params, &p); err != nil || p.Name == "" {
		e.reply(r.ID, nil, &rpcError{Code: -32602, Message: "tools/call 参数非法"})
		return
	}
	toolsMu.RLock()
	te, ok := toolsReg[p.Name]
	toolsMu.RUnlock()
	if !ok {
		e.reply(r.ID, nil, &rpcError{Code: -32602, Message: "未知工具 " + p.Name})
		return
	}
	res, rerr := te.h(e, ctx, p.Arguments)
	e.reply(r.ID, res, rerr)
}

// handleNotification 只处理 notifications/cancelled（取消当前 in-flight 请求）。
// 在读 goroutine 内直接调用，不进串行队列——取消必须立即生效。
func (e *engine) handleNotification(r rpcRequest) {
	if r.Method != "notifications/cancelled" {
		return
	}
	var p struct {
		RequestID json.RawMessage `json:"requestId"`
	}
	if json.Unmarshal(r.Params, &p) != nil {
		return
	}
	e.mu.Lock()
	cancel, ok := e.inFlight[string(p.RequestID)]
	e.mu.Unlock()
	if ok {
		cancel()
	}
}
