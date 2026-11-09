package execengine

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sync"
)

// MaxLineBytes 单条 NDJSON 行上限（spec §4.5）。
const MaxLineBytes = 64 << 20

// errLineTooLong 序列化后的行超过 MaxLineBytes；调用方可回送小体积错误响应。
var errLineTooLong = errors.New("execengine: NDJSON 行超过单行上限")

// JSON-RPC 与 MCP 错误码。
const (
	ErrCodeTimeout   = -32001 // exec 超时/取消，进程树已终止
	ErrCodeNotUnique = -32002 // file_edit oldText 非唯一
	ErrCodeNotFound  = -32003 // 目标不存在（文件/进程）
	ErrCodeInternal  = -32603 // JSON-RPC 内部错误（采集/结束进程失败等）
)

// mcpProtocolVersion exec 通道 MCP 协议版本，恒定返回不协商。
const mcpProtocolVersion = "2025-06-18"

// AgentVersion serverInfo 用；main 启动时以 agent.Version 覆盖
// （依赖方向 agent→execengine，execengine 不反向依赖 agent）。
var AgentVersion = "0.1.0"

// AgentName serverInfo 用；main 按平台覆盖（agent-win / agent-linux），测试默认 agent。
var AgentName = "agent"

// rpcError JSON-RPC 错误对象。
type rpcError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

func (e *rpcError) Error() string { return fmt.Sprintf("rpc %d: %s", e.Code, e.Message) }

type rpcRequest struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params,omitempty"`
}

// isNotification 无 id 字段即为通知（不回响应）。
func (r rpcRequest) isNotification() bool { return len(r.ID) == 0 }

type rpcResponse struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Result  any             `json:"result,omitempty"`
	Error   *rpcError       `json:"error,omitempty"`
}

// rpcNotification 服务端主动通知（Task 8 的 ada/stdout、ada/stderr 流式块）。
type rpcNotification struct {
	JSONRPC string `json:"jsonrpc"`
	Method  string `json:"method"`
	Params  any    `json:"params,omitempty"`
}

// ndjsonWriter 线程安全地写 NDJSON 行（响应 worker 与 exec 流式通知并发写）。
type ndjsonWriter struct {
	mu sync.Mutex
	w  io.Writer
}

func (w *ndjsonWriter) send(v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	// 读侧扫描器按 MaxLineBytes 限行；写侧超限必须在此拦下，否则对端
	// bufio.Scanner 报 ErrTooLong 并丢弃整条通道。
	if len(b)+1 > MaxLineBytes {
		return errLineTooLong
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	if _, err := w.w.Write(append(b, '\n')); err != nil {
		return err
	}
	return nil
}
