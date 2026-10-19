package execengine

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"sync"

	"github.com/alpha/ada-vinci/internal/proto"
)

// Options execengine 行为参数（测试注入小限额/假采集器）。
type Options struct {
	MaxOutputBytes int64        // stdout+stderr 合并预算，0 = 16 MiB
	ReadChunk      int          // 流式读块，0 = 16 KiB
	Collector      SysCollector // 进程/系统工具采集器，nil = 真实实现（Task 12）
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

// Serve 在一条 exec 通道上运行 MCP server：读 goroutine 逐行解析请求喂给
// reqs 通道，worker 串行分发；通知不经队列直接处理（取消须立即生效）。
// 阻塞至 EOF/读取错误/ctx 取消。
func Serve(ctx context.Context, rw io.ReadWriter, opts Options) error {
	opts = opts.withDefaults()
	// 仅 proto.Channel 具备带原因码的半关闭；测试用 net.Pipe 等实现退化为 no-op。
	abort := func() {}
	if cr, ok := rw.(interface{ CloseReason(uint16) error }); ok {
		// 输出排空停滞说明结果可能已被截断。协议 v1 没有专门的「排空失败」
		// 关闭码，用 PROTOCOL 作通用异常关闭（同 agent/forward.go 的上游
		// 错误处理）；用 NORMAL 会把截断伪装成正常结束。
		abort = func() { _ = cr.CloseReason(proto.CloseProtocol) }
	}
	e := &engine{
		w:        &ndjsonWriter{w: rw},
		opts:     opts,
		abort:    abort,
		inFlight: map[string]context.CancelFunc{},
	}
	reqs := make(chan rpcRequest)
	workerDone := make(chan struct{})
	// serveCtx 随 Serve 返回而取消：客户端断开后必须终止在途命令，
	// 否则 NoTimeouts 的 exec 会让 worker 永不返回、CLOSE 永不上送。
	serveCtx, cancelServe := context.WithCancel(ctx)
	go func() {
		defer close(workerDone)
		for r := range reqs {
			if serveCtx.Err() != nil {
				continue // 通道已结束：丢弃排队请求，不再启动新命令
			}
			e.dispatch(serveCtx, r)
		}
	}()
	// 所有退出路径统一收尾：先取消在途 exec（杀树），再关 reqs 排干队列。
	// 不在这里主动发 CLOSE：调用方（agent/route）负责以 NORMAL 关闭通道，
	// 无条件 abort 会把正常结束伪装成协议错误。
	defer func() {
		cancelServe()
		close(reqs)
		<-workerDone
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
			e.w.send(rpcResponse{JSONRPC: "2.0", ID: json.RawMessage("null"), Error: &rpcError{Code: -32700, Message: "解析失败"}})
			continue
		}
		if r.isNotification() {
			e.handleNotification(r)
			continue
		}
		select {
		case reqs <- r:
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	if err := sc.Err(); err != nil {
		e.w.send(rpcResponse{JSONRPC: "2.0", ID: json.RawMessage("null"), Error: &rpcError{Code: -32700, Message: "行超长或读取失败"}})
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
}

func (e *engine) dispatch(ctx context.Context, r rpcRequest) {
	switch r.Method {
	case "initialize":
		e.reply(r.ID, map[string]any{
			"protocolVersion": mcpProtocolVersion,
			"capabilities":    map[string]any{"tools": map[string]any{"listChanged": false}},
			"serverInfo":      map[string]any{"name": "ada-agent", "version": AgentVersion},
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
	// 登记 in-flight 以支持 notifications/cancelled；完成后取消并清理登记。
	cctx, cancel := context.WithCancel(ctx)
	key := string(r.ID)
	e.mu.Lock()
	e.inFlight[key] = cancel
	e.mu.Unlock()
	defer func() {
		cancel()
		e.mu.Lock()
		delete(e.inFlight, key)
		e.mu.Unlock()
	}()
	res, rerr := te.h(e, cctx, p.Arguments)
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
