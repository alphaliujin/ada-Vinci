// ChatEventReducerTests.swift
// ChatEventReducer 与聊天消息模型的契约测试（Task 10）。
//
// 覆盖范围（与任务规格一一对应）：
// - textDelta / thinkingDelta 只累积到流式缓冲，不产出消息；
// - assistantText / assistantThinking 产出完整消息并清空对应缓冲
//   （完整消息替换流式内容，而不是把缓冲另存一条）；
// - toolUse 记录工具名并产出消息，toolResult 依据 tool_use id 关联名称；
// - toolProgress 只更新进度字典，不产出消息；
// - permissionDenied 转为 system 消息（工具名缺失时回退「未知工具」）；
// - result 清空两个流式缓冲、记录 lastResult 并产出 result 消息；
// - system/init 产出「会话已就绪」system 消息，其它 subtype 忽略；
// - 消息顺序为追加式，且时间戳使用调用方注入的 now；
// - ChatSession / ChatMessage.Kind / ClaudeResultSummary 的 Codable 往返
//   （含全部关联值分支与可选字段有值/为 nil 两种形态）。
//
// 所有断言使用固定时间与精确期望值，保证 Task 13（持久化）与
// Task 14（渲染）依赖的模型形状稳定。

import Foundation
import XCTest
@testable import AdaControllerCore

final class ChatEventReducerTests: XCTestCase {

    /// 固定基准时间：用于断言消息时间戳确实来自注入的 now。
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - 测试支撑

    /// 取出全部消息的 kind，便于按顺序整体断言。
    private func kinds(_ reducer: ChatEventReducer) -> [ChatMessage.Kind] {
        reducer.messages.map(\.kind)
    }

    /// 断言 reducer 恰好有 expectedCount 条消息，且时间戳全部等于 expected。
    private func assertTimestamps(_ reducer: ChatEventReducer,
                                  _ expected: [Date],
                                  file: StaticString = #filePath,
                                  line: UInt = #line) {
        XCTAssertEqual(reducer.messages.count, expected.count,
                       "消息数量不符，实际 \(reducer.messages)", file: file, line: line)
        XCTAssertEqual(reducer.messages.map(\.timestamp), expected,
                       "消息时间戳应使用注入的 now", file: file, line: line)
    }

    // MARK: - API 错误

    /// CLI 网关不可达时会连续重试：相同原因只呈现一条，变化后再追加。
    func testAPIErrorRendersOnceAndDeduplicatesConsecutive() {
        var reducer = ChatEventReducer()
        let expected = ChatMessage.Kind.system(
            text: "模型 API 连接失败：Connection refused。请检查网络或本地模型网关后重试。")

        reducer.apply(.apiError(message: "Connection refused"), now: now)
        reducer.apply(.apiError(message: "Connection refused"), now: now)
        XCTAssertEqual(kinds(reducer), [expected])

        reducer.apply(.apiError(message: "Timed out"), now: now)
        XCTAssertEqual(kinds(reducer).count, 2)
        XCTAssertEqual(kinds(reducer).last,
                       .system(text: "模型 API 连接失败：Timed out。"
                               + "请检查网络或本地模型网关后重试。"))
    }

    // MARK: - 流式文本
    /// textDelta 逐段累积到 streamingText，不产出消息；
    /// 随后 assistantText 产出唯一一条 assistant 消息，并清空流式缓冲。
    func testTextDeltasAccumulateThenCompleteMessageReplacesStreaming() {
        var reducer = ChatEventReducer()

        reducer.apply(.textDelta("你"), now: now)
        reducer.apply(.textDelta("好"), now: now)
        XCTAssertEqual(reducer.streamingText, "你好", "增量应按顺序累积")
        XCTAssertEqual(reducer.streamingThinking, "")
        XCTAssertTrue(reducer.messages.isEmpty, "仅增量时不应产出消息")

        reducer.apply(.assistantText("你好"), now: now)
        XCTAssertEqual(reducer.streamingText, "", "完整消息到达后应清空流式缓冲")
        XCTAssertEqual(kinds(reducer), [.assistant(text: "你好")])
        assertTimestamps(reducer, [now])
    }

    /// 完整 assistantText 替换流式缓冲而不是追加一条重复消息：
    /// 多次增量后仍只产生 1 条消息。
    func testAssistantTextReplacesRatherThanDuplicatesStreamedText() {
        var reducer = ChatEventReducer()

        reducer.apply(.textDelta("流"), now: now)
        reducer.apply(.textDelta("式"), now: now)
        reducer.apply(.textDelta("文本"), now: now)
        XCTAssertTrue(reducer.messages.isEmpty)

        reducer.apply(.assistantText("流式文本"), now: now)
        XCTAssertEqual(reducer.messages.count, 1,
                       "完整消息应替换流式缓冲，而不是把缓冲另存为第二条消息")
        XCTAssertEqual(kinds(reducer), [.assistant(text: "流式文本")])
        XCTAssertEqual(reducer.streamingText, "")
    }

    // MARK: - 思考与工具调用

    /// thinkingDelta 累积后由 assistantThinking 收束为独立的 thinking 消息；
    /// toolUse 再产出独立的 toolUse 消息（含 id/name/inputJSON）。
    func testThinkingAndToolUseBecomeSeparateMessages() {
        var reducer = ChatEventReducer()

        reducer.apply(.thinkingDelta("先"), now: now)
        reducer.apply(.thinkingDelta("想"), now: now)
        XCTAssertEqual(reducer.streamingThinking, "先想")
        XCTAssertTrue(reducer.messages.isEmpty)

        reducer.apply(.assistantThinking("先想"), now: now)
        XCTAssertEqual(reducer.streamingThinking, "", "完整思考块到达后应清空流式缓冲")

        reducer.apply(.toolUse(id: "toolu_1", name: "Bash",
                               inputJSON: #"{"command":"ls"}"#), now: now)

        XCTAssertEqual(kinds(reducer), [
            .thinking(text: "先想"),
            .toolUse(id: "toolu_1", name: "Bash", inputJSON: #"{"command":"ls"}"#),
        ])
        XCTAssertEqual(reducer.streamingText, "", "thinking 收束不应影响文本缓冲")
        assertTimestamps(reducer, [now, now])
    }

    /// toolResult 通过 tool_use id 关联出工具名；未知 id 回退为 "tool"。
    func testToolResultAppendedWithMatchingID() {
        var reducer = ChatEventReducer()

        reducer.apply(.toolUse(id: "toolu_1", name: "mcp__ada__exec",
                               inputJSON: #"{"machine":"win-pc"}"#), now: now)
        reducer.apply(.toolResult(id: "toolu_1", output: "命令输出", isError: false), now: now)
        XCTAssertEqual(reducer.messages.last?.kind,
                       .toolResult(id: "toolu_1", name: "mcp__ada__exec",
                                   output: "命令输出", isError: false, durationMs: nil))

        // 未见过 tool_use 的 id：名称回退为 "tool"，仍产出消息（isError 透传）。
        reducer.apply(.toolResult(id: "toolu_unknown", output: "失败原因", isError: true), now: now)
        XCTAssertEqual(reducer.messages.last?.kind,
                       .toolResult(id: "toolu_unknown", name: "tool",
                                   output: "失败原因", isError: true, durationMs: nil))

        XCTAssertEqual(reducer.messages.count, 3)
        assertTimestamps(reducer, [now, now, now])
    }

    /// toolProgress 只按 id 更新进度字典（后值覆盖前值），不产出消息。
    func testToolProgressUpdatesDictionaryOnly() {
        var reducer = ChatEventReducer()

        reducer.apply(.toolProgress(id: "toolu_1", name: "Bash", elapsedSeconds: 30), now: now)
        XCTAssertEqual(reducer.toolProgress, ["toolu_1": 30])
        XCTAssertTrue(reducer.messages.isEmpty)

        reducer.apply(.toolProgress(id: "toolu_1", name: "Bash", elapsedSeconds: 61), now: now)
        reducer.apply(.toolProgress(id: "toolu_2", name: "Read", elapsedSeconds: 3), now: now)
        XCTAssertEqual(reducer.toolProgress, ["toolu_1": 61, "toolu_2": 3])
        XCTAssertTrue(reducer.messages.isEmpty, "进度心跳不应产生聊天消息")
    }

    // MARK: - 权限拒绝

    /// permissionDenied → system 消息；toolName 缺失时回退「未知工具」。
    func testPermissionDeniedBecomesSystemMessage() {
        var reducer = ChatEventReducer()

        reducer.apply(.permissionDenied(toolName: "Bash", toolUseID: "toolu_1"), now: now)
        reducer.apply(.permissionDenied(toolName: nil, toolUseID: nil), now: now)

        XCTAssertEqual(kinds(reducer), [
            .system(text: "权限被拒绝：Bash"),
            .system(text: "权限被拒绝：未知工具"),
        ])
        assertTimestamps(reducer, [now, now])
    }

    // MARK: - 轮次结束

    /// result 清空两个流式缓冲、更新 lastResult，并产出 result 消息；
    /// 错误轮次同样落一条 result 消息。
    func testResultClearsStreamingAndStoresSummary() {
        var reducer = ChatEventReducer()

        reducer.apply(.textDelta("部分文本"), now: now)
        reducer.apply(.thinkingDelta("部分思考"), now: now)
        XCTAssertEqual(reducer.streamingText, "部分文本")
        XCTAssertEqual(reducer.streamingThinking, "部分思考")

        let finishedAt = now.addingTimeInterval(5)
        reducer.apply(.result(isError: false,
                              summary: "完成远程命令",
                              costUSD: 0.0123,
                              durationMs: 1234,
                              sessionID: "sess-9"),
                      now: finishedAt)

        XCTAssertEqual(reducer.streamingText, "", "result 应清空文本缓冲")
        XCTAssertEqual(reducer.streamingThinking, "", "result 应清空思考缓冲")
        XCTAssertEqual(reducer.lastResult,
                       ClaudeResultSummary(summary: "完成远程命令", isError: false,
                                           costUSD: 0.0123, durationMs: 1234,
                                           sessionID: "sess-9"))
        XCTAssertEqual(kinds(reducer), [
            .result(summary: "完成远程命令", costUSD: 0.0123, durationMs: 1234, isError: false),
        ])
        assertTimestamps(reducer, [finishedAt])

        // 错误轮次：lastResult 覆盖为最新一次，消息继续追加。
        reducer.apply(.result(isError: true,
                              summary: "error_max_turns",
                              costUSD: nil,
                              durationMs: nil,
                              sessionID: nil),
                      now: finishedAt.addingTimeInterval(1))
        XCTAssertEqual(reducer.lastResult,
                       ClaudeResultSummary(summary: "error_max_turns", isError: true,
                                           costUSD: nil, durationMs: nil, sessionID: nil))
        XCTAssertEqual(reducer.messages.count, 2)
        XCTAssertEqual(reducer.messages.last?.kind,
                       .result(summary: "error_max_turns", costUSD: nil,
                               durationMs: nil, isError: true))
    }

    // MARK: - system/init

    /// system/init 产出「会话已就绪」system 消息；sessionID 缺失时显示「未知」；
    /// 其它 system subtype（如 compact_boundary）不产出消息。
    func testSystemInitBecomesSystemMessage() {
        var reducer = ChatEventReducer()

        reducer.apply(.system(subtype: "init", sessionID: "sess-1"), now: now)
        reducer.apply(.system(subtype: "compact_boundary", sessionID: "sess-1"),
                      now: now.addingTimeInterval(1))
        reducer.apply(.system(subtype: "api_retry", sessionID: nil),
                      now: now.addingTimeInterval(2))
        reducer.apply(.system(subtype: "init", sessionID: nil),
                      now: now.addingTimeInterval(3))

        XCTAssertEqual(kinds(reducer), [
            .system(text: "Claude 会话已就绪（sess-1）"),
            .system(text: "Claude 会话已就绪（未知）"),
        ])
        assertTimestamps(reducer, [now, now.addingTimeInterval(3)])
    }

    // MARK: - 顺序与时间戳

    /// 混合事件序列：消息严格按追加顺序排列，每条时间戳为当次 apply 注入的 now。
    func testMessageOrderPreserved() {
        var reducer = ChatEventReducer()

        let t1 = now
        let t2 = now.addingTimeInterval(1)
        let t3 = now.addingTimeInterval(2)
        let t4 = now.addingTimeInterval(3)
        let t5 = now.addingTimeInterval(4)
        let t6 = now.addingTimeInterval(5)

        reducer.apply(.assistantText("先读文件"), now: t1)
        reducer.apply(.toolUse(id: "toolu_1", name: "Read",
                               inputJSON: #"{"file_path":"/tmp/a"}"#), now: t2)
        reducer.apply(.toolResult(id: "toolu_1", output: "文件内容", isError: false), now: t3)
        reducer.apply(.permissionDenied(toolName: "Bash", toolUseID: nil), now: t4)
        reducer.apply(.assistantText("完成"), now: t5)
        reducer.apply(.result(isError: false, summary: "完成",
                              costUSD: nil, durationMs: nil, sessionID: nil), now: t6)

        XCTAssertEqual(kinds(reducer), [
            .assistant(text: "先读文件"),
            .toolUse(id: "toolu_1", name: "Read", inputJSON: #"{"file_path":"/tmp/a"}"#),
            .toolResult(id: "toolu_1", name: "Read", output: "文件内容",
                        isError: false, durationMs: nil),
            .system(text: "权限被拒绝：Bash"),
            .assistant(text: "完成"),
            .result(summary: "完成", costUSD: nil, durationMs: nil, isError: false),
        ])
        assertTimestamps(reducer, [t1, t2, t3, t4, t5, t6])
    }

    // MARK: - 模型 Codable

    /// ChatSession 经 JSON 往返后完全相等：验证 ChatMessage.Kind 的关联值
    /// Codable 合成覆盖全部 7 个分支，且 UsageSummary 可选字段正确保留。
    func testChatSessionCodableRoundTripPreservesAllKinds() throws {
        let messages: [ChatMessage] = [
            ChatMessage(kind: .user(text: "你好"), timestamp: now),
            ChatMessage(kind: .assistant(text: "**你好**"), timestamp: now.addingTimeInterval(1)),
            ChatMessage(kind: .thinking(text: "思考中"), timestamp: now.addingTimeInterval(2)),
            ChatMessage(kind: .toolUse(id: "toolu_1", name: "Bash", inputJSON: #"{"a":1}"#),
                        timestamp: now.addingTimeInterval(3)),
            ChatMessage(kind: .toolResult(id: "toolu_1", name: "Bash", output: "ok",
                                          isError: false, durationMs: 12),
                        timestamp: now.addingTimeInterval(4)),
            ChatMessage(kind: .system(text: "提示"), timestamp: now.addingTimeInterval(5)),
            ChatMessage(kind: .result(summary: "完成", costUSD: 0.1,
                                      durationMs: 1000, isError: false),
                        timestamp: now.addingTimeInterval(6)),
        ]
        let session = ChatSession(claudeSessionID: "sess-1",
                                  title: "会话标题",
                                  createdAt: now,
                                  updatedAt: now.addingTimeInterval(6),
                                  messages: messages,
                                  usage: UsageSummary(lastCostUSD: 0.1,
                                                      lastDurationMs: 1000,
                                                      lastSessionID: "sess-1"))

        let data = try JSONEncoder().encode(session)
        let decoded = try JSONDecoder().decode(ChatSession.self, from: data)
        XCTAssertEqual(decoded, session)
    }

    /// ClaudeResultSummary JSON 往返：可选字段有值与全 nil 两种形态都无损。
    func testClaudeResultSummaryCodableRoundTrip() throws {
        let full = ClaudeResultSummary(summary: "完成远程命令", isError: false,
                                       costUSD: 0.0123, durationMs: 1234,
                                       sessionID: "sess-9")
        let fullData = try JSONEncoder().encode(full)
        XCTAssertEqual(try JSONDecoder().decode(ClaudeResultSummary.self, from: fullData), full)

        let empty = ClaudeResultSummary(summary: "error_max_turns", isError: true,
                                        costUSD: nil, durationMs: nil, sessionID: nil)
        let emptyData = try JSONEncoder().encode(empty)
        XCTAssertEqual(try JSONDecoder().decode(ClaudeResultSummary.self, from: emptyData), empty)
    }
}
