// ChatEventReducer.swift
// 把 ClaudeEvent 事件流归约为聊天消息与流式状态（纯值类型、无并发副作用）。
//
// 职责边界：
// - 输入：ClaudeStreamDecoder 产出的 ClaudeEvent（Task 9）；
// - 输出：追加式消息列表 + 流式文本/思考缓冲 + 工具进度 + 最近一次 result 摘要；
// - 不做 I/O、不持有 actor/定时器，调用方（聊天视图模型，Task 12）
//   负责把行事件喂给 apply 并读取状态刷新 UI。
//
// 流式语义（关键，容易出错）：
// - text_delta / thinking_delta 只累积到 streamingText / streamingThinking，
//   供界面逐字渲染；
// - 随后到达的 assistant 完整块（assistantText / assistantThinking）是同一段
//   内容的最终版本，归约器直接追加完整消息并清空缓冲——绝不能把缓冲再落成
//   第二条消息，否则界面会出现「流式草稿 + 完整消息」的重复内容；
// - result 是轮次收尾，同样清空两个缓冲，防止残留文本串到下一轮。
//
// 工具结果关联：
// - CLI 的 tool_result 只携带 tool_use id，不带工具名；归约器用私有字典
//   toolNames 记住每个 tool_use 的名称，结果消息才能显示可读的工具名。
//   未知 id 回退为 "tool"，保证任何输入都有确定输出。

import Foundation

/// 会话事件归约器：维护一段对话在内存中的即时状态。
///
/// 值语义 + Sendable：复制 reducer 即得到独立快照，便于在测试或线程间传递；
/// 所有公开状态均为只读（private(set)），只能通过 `apply` 推进。
public struct ChatEventReducer: Sendable {
    /// 已归约完成的聊天消息，严格按追加顺序排列。
    public private(set) var messages: [ChatMessage]
    /// 尚未被完整 assistant 文本替换的流式文本缓冲。
    public private(set) var streamingText: String
    /// 尚未被完整思考块替换的流式思考缓冲。
    public private(set) var streamingThinking: String
    /// 正在运行的工具进度：tool_use id → 已用秒数（心跳覆盖更新）。
    public private(set) var toolProgress: [String: Int]
    /// 最近一次 result 的结构化摘要；尚未收到 result 时为 nil。
    public private(set) var lastResult: ClaudeResultSummary?
    /// tool_use id → 工具名；仅供本归约器内部关联 tool_result 使用。
    private var toolNames: [String: String]

    /// 全部状态从空会话开始。
    public init() {
        self.messages = []
        self.streamingText = ""
        self.streamingThinking = ""
        self.toolProgress = [:]
        self.lastResult = nil
        self.toolNames = [:]
    }

    /// 应用一个事件，按需追加消息或更新流式状态。
    ///
    /// - Parameters:
    ///   - event: 解码器产出的业务事件；
    ///   - now: 消息时间戳（缺省当前时间；测试注入固定值）。
    /// 消息一律追加到 `messages` 末尾，不做排序或合并。
    public mutating func apply(_ event: ClaudeEvent, now: Date = Date()) {
        switch event {
        case .textDelta(let text):
            // 流式增量：只累积，不产出消息。
            streamingText += text

        case .thinkingDelta(let text):
            // 思考增量：与文本缓冲相互独立。
            streamingThinking += text

        case .assistantText(let text):
            // 完整文本到达：追加唯一一条消息，并用它替换（清空）流式缓冲。
            // 注意：不能把 streamingText 另存为消息，否则内容重复。
            messages.append(ChatMessage(kind: .assistant(text: text), timestamp: now))
            streamingText = ""

        case .assistantThinking(let text):
            messages.append(ChatMessage(kind: .thinking(text: text), timestamp: now))
            streamingThinking = ""

        case .toolUse(let id, let name, let inputJSON):
            // 先记住工具名，供后续 tool_result（仅携带 id）关联。
            toolNames[id] = name
            messages.append(ChatMessage(kind: .toolUse(id: id, name: name, inputJSON: inputJSON),
                                        timestamp: now))

        case .toolResult(let id, let output, let isError):
            // 工具名按 id 回查；未知 id（如复用了历史会话的消息片段）回退 "tool"。
            let name = toolNames[id] ?? "tool"
            messages.append(ChatMessage(kind: .toolResult(id: id, name: name,
                                                          output: output, isError: isError,
                                                          durationMs: nil),
                                        timestamp: now))

        case .toolProgress(let id, _, let elapsedSeconds):
            // 心跳只更新「运行中」进度，不进聊天记录。
            toolProgress[id] = elapsedSeconds

        case .permissionDenied(let toolName, _):
            // 权限拒绝以 system 消息对话化呈现；工具名缺失时回退「未知工具」。
            let name = toolName ?? "未知工具"
            messages.append(ChatMessage(kind: .system(text: "权限被拒绝：\(name)"),
                                        timestamp: now))

        case .apiError(let message):
            // CLI 在网关不可达时会连续重试；相同原因只呈现一条，避免刷屏。
            let text = "模型 API 连接失败：\(message)。"
                + "请检查网络或本地模型网关后重试。"
            if case .system(let last)? = messages.last?.kind, last == text { return }
            messages.append(ChatMessage(kind: .system(text: text), timestamp: now))

        case .result(let isError, let summary, let costUSD, let durationMs, let sessionID):
            // 轮次收尾：记录摘要、清空两个流式缓冲（防止残留文本串到下一轮），
            // 再追加一条 result 消息供界面展示成本/耗时。
            lastResult = ClaudeResultSummary(summary: summary, isError: isError,
                                             costUSD: costUSD, durationMs: durationMs,
                                             sessionID: sessionID)
            streamingText = ""
            streamingThinking = ""
            messages.append(ChatMessage(kind: .result(summary: summary, costUSD: costUSD,
                                                      durationMs: durationMs, isError: isError),
                                        timestamp: now))

        case .system(let subtype, let sessionID):
            // 目前只把 init 呈现为「会话已就绪」；compact_boundary / api_retry 等
            // 属于旁路通知，不进入聊天记录（保持消息流简洁）。
            guard subtype == "init" else { return }
            let session = sessionID ?? "未知"
            messages.append(ChatMessage(kind: .system(text: "Claude 会话已就绪（\(session)）"),
                                        timestamp: now))
        }
    }
}
