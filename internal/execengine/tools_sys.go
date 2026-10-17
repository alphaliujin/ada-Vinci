package execengine

import (
	"context"
	"encoding/json"
	"errors"
)

func init() {
	registerTool("process_list", "进程列表（pid/name/cpu%/RSS）",
		json.RawMessage(`{"type":"object","properties":{}}`),
		func(e *engine, ctx context.Context, args json.RawMessage) (any, *rpcError) {
			return e.processList(ctx, args)
		})
	registerTool("process_kill", "结束进程（单 PID，非树）",
		json.RawMessage(`{"type":"object","required":["pid"],"properties":{"pid":{"type":"integer"}}}`),
		func(e *engine, ctx context.Context, args json.RawMessage) (any, *rpcError) {
			return e.processKill(ctx, args)
		})
	registerTool("system_info", "系统信息",
		json.RawMessage(`{"type":"object","properties":{}}`),
		func(e *engine, ctx context.Context, args json.RawMessage) (any, *rpcError) {
			return e.systemInfo(ctx, args)
		})
}

// errProcNotFound 目标进程不存在；toolHandler 层映射为 -32003。
var errProcNotFound = errors.New("进程不存在")

// collector 取注入或真实采集器（测试注入 Options.Collector，生产用 realCollector）。
func (e *engine) collector() SysCollector {
	if e.opts.Collector != nil {
		return e.opts.Collector
	}
	return realCollector
}

func (e *engine) processList(ctx context.Context, args json.RawMessage) (any, *rpcError) {
	procs, err := e.collector().ListProcesses(ctx)
	if err != nil {
		return nil, &rpcError{Code: ErrCodeInternal, Message: "采集失败: " + err.Error()}
	}
	return map[string]any{"processes": procs}, nil
}

func (e *engine) processKill(ctx context.Context, args json.RawMessage) (any, *rpcError) {
	var p struct {
		PID int `json:"pid"`
	}
	if err := json.Unmarshal(args, &p); err != nil || p.PID <= 0 {
		return nil, &rpcError{Code: -32602, Message: "pid 必填且为正"}
	}
	if err := e.collector().KillProcess(ctx, p.PID); err != nil {
		// 只有明确「不存在」才是 -32003；权限/系统调用失败等归内部错误。
		if errors.Is(err, errProcNotFound) {
			return nil, &rpcError{Code: ErrCodeNotFound, Message: err.Error()}
		}
		return nil, &rpcError{Code: ErrCodeInternal, Message: "结束进程失败: " + err.Error()}
	}
	return map[string]any{"killed": true}, nil
}

func (e *engine) systemInfo(ctx context.Context, args json.RawMessage) (any, *rpcError) {
	si, err := e.collector().SystemInfo(ctx)
	if err != nil {
		return nil, &rpcError{Code: ErrCodeInternal, Message: "采集失败: " + err.Error()}
	}
	return si, nil
}
