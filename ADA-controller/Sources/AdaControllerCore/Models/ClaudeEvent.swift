// ClaudeEvent.swift
// claude CLI stream-json 输出的事件模型（值语义，可比较、可跨并发传递）。
//
// 这些类型是 ClaudeStreamDecoder 的产物，也是后续 ChatEventReducer（消息归约）
// 与 ControlChannel（权限/控制通道）的输入契约；字段名与签名已经固定，
// 下游任务直接依赖，不要随意改名。
//
// 设计取舍：
// - 事件全部使用值语义的 enum/struct，便于在测试中精确断言，也便于跨 actor 传递；
// - 工具参数与控制请求以 JSON 字符串（inputJSON/requestJSON/responseJSON）保留，
//   由展示层决定如何格式化；解码阶段不把任意工具参数解析成具体 Swift 类型，
//   从而对未来 CLI 版本的新工具保持兼容；
// - JSON 字符串一律为「紧凑 + 键排序」形式，保证相同语义产出稳定文本。

import Foundation

/// 从一行 stream-json 中解析出的业务事件。
///
/// 对应 CLI 2.1.296 / Agent SDK 0.3.x 的 stdout 协议：
/// system、assistant 内容块、user 工具结果、stream_event 增量、
/// tool_progress 心跳与 result 轮次收尾。
public enum ClaudeEvent: Equatable, Sendable {
    /// system 事件；subtype 为 "init"、"compact_boundary"、"api_retry" 等，
    /// sessionID 在 CLI 提供时透传。
    case system(subtype: String, sessionID: String?)
    /// assistant 消息中的文本块。
    case assistantText(String)
    /// assistant 消息中的思考块（extended thinking）。
    case assistantThinking(String)
    /// assistant 发起的工具调用；inputJSON 为工具入参的紧凑排序 JSON。
    case toolUse(id: String, name: String, inputJSON: String)
    /// 工具执行结果；isError 来自 tool_result.is_error（缺省 false）。
    case toolResult(id: String, output: String, isError: Bool)
    /// 助手文本的流式增量（stream_event/content_block_delta/text_delta）。
    case textDelta(String)
    /// 思考内容的流式增量（thinking_delta）。
    case thinkingDelta(String)
    /// 工具运行心跳（约 30 秒一次）；elapsedSeconds 为四舍五入后的已用秒数。
    case toolProgress(id: String, name: String, elapsedSeconds: Int)
    /// 权限被拒通知（system/permission_denied）；两个字段都可能缺失。
    case permissionDenied(toolName: String?, toolUseID: String?)
    /// 模型 API 调用失败（system/api_error）；message 为 CLI 给出的可读原因。
    case apiError(message: String)
    /// 一轮生成结束；summary 为 result 文本或 subtype 回退，cost/duration/session 可选。
    case result(isError: Bool, summary: String, costUSD: Double?, durationMs: Int?, sessionID: String?)
}

/// CLI 通过 stdio 控制协议发来（或 App 将要回应）的非权限类控制请求。
///
/// subtype 例如 "initialize"、"interrupt"、"set_model"、"set_permission_mode"；
/// requestJSON 为整个 request 对象的紧凑排序 JSON，原样交给控制通道处理。
public struct ControlRequest: Equatable, Sendable {
    /// CLI 分配的请求 id；回执时必须原样带回。
    public var requestID: String
    /// 请求类型（request.subtype）。
    public var subtype: String
    /// 整个 request 对象的紧凑排序 JSON。
    public var requestJSON: String

    /// 逐字段构造；只供同一模块与测试使用，避免引入额外派生值。
    public init(requestID: String, subtype: String, requestJSON: String) {
        self.requestID = requestID
        self.subtype = subtype
        self.requestJSON = requestJSON
    }
}

/// 一次工具调用的权限询问（control_request/request.subtype == "can_use_tool"）。
///
/// `id` 与 `requestID` 相同，直接作为 SwiftUI sheet 的 Identifiable 标识；
/// 控制通道用它回写 control_response，并在超时后 fail closed（拒绝）。
public struct PermissionRequest: Identifiable, Equatable, Sendable {
    /// 权限请求 id（即 control_request.request_id）。
    public var id: String
    /// 待确认的工具名；CLI 未提供时为 "unknown"。
    public var toolName: String
    /// 工具入参的紧凑排序 JSON；CLI 未提供时为 "{}"。
    public var inputJSON: String
    /// 对应的 assistant tool_use id，用于关联工具卡片；可能缺失。
    public var toolUseID: String?
    /// 发起时间（由 decode 的 now 参数注入，测试可固定）。
    public var requestedAt: Date
    /// 「本会话允许」规则的键；nil 时使用 toolName。适配器可提供规范化身份
    /// （例如 Hermes 的 kind + rawInput 签名），避免 agent 自报标题被复用绕过。
    public var allowRuleKey: String?

    /// 逐字段构造；requestedAt 由解码器注入，保证同一次解析内时间一致。
    public init(id: String,
                toolName: String,
                inputJSON: String,
                toolUseID: String?,
                requestedAt: Date,
                allowRuleKey: String? = nil) {
        self.id = id
        self.toolName = toolName
        self.inputJSON = inputJSON
        self.toolUseID = toolUseID
        self.requestedAt = requestedAt
        self.allowRuleKey = allowRuleKey
    }
}

/// 一行 stdout 的全部解码结果。
///
/// 采用数组而不是单个值：assistant/user 的 content 数组可能在一行里包含
/// 多个文本/工具块；同时未知与非法输入也被显式建模，调用方（日志/原始事件
/// 面板）无需再自行判断，解码器保证不抛错、不崩溃。
public enum ClaudeStreamItem: Equatable, Sendable {
    /// 可消费的业务事件。
    case event(ClaudeEvent)
    /// CLI 发起的工具权限询问（需要 UI 呈现并回执）。
    case permissionRequest(requestID: String, request: PermissionRequest)
    /// CLI 发起的其它控制请求（initialize / interrupt / set_model 等）。
    case controlRequest(ControlRequest)
    /// CLI 对 App 主动请求的回执（携带整个 response 对象的 JSON）。
    case controlResponse(requestID: String, responseJSON: String)
    /// CLI 撤回一个尚未回执的 control_request（设计文档 §6.5 的 control_cancel_request）。
    /// requestID 是被撤回请求的 id；控制通道据此取消对应的权限询问 / 等待。
    case controlCancelRequest(requestID: String)
    /// 未知的顶层类型：忽略但保留 type，便于日志与兼容未来版本。
    case unknown(type: String)
    /// 非法 JSON 行：保留截断后的原文前缀，便于「原始事件」排查。
    case invalid(String)
}
