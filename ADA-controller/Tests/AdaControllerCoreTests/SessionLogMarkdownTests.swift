// SessionLogMarkdownTests.swift
// 会话日志 Markdown 格式化：日志只记录界面默认展示的内容，
// 不记录思考过程与工具展开详情（参数 JSON / 输出原文）。

import XCTest
@testable import AdaControllerCore

final class SessionLogMarkdownTests: XCTestCase {

    private func date(_ hour: Int, _ minute: Int, _ second: Int) -> Date {
        var components = DateComponents()
        components.year = 2026
        components.month = 12
        components.day = 15
        components.hour = hour
        components.minute = minute
        components.second = second
        components.timeZone = .current
        return Calendar(identifier: .gregorian).date(from: components)!
    }

    private func rendered(_ kind: ChatMessage.Kind,
                       at time: Date = SessionLogMarkdownTests.sampleTime) -> String? {
        SessionLogMarkdown.entry(for: ChatMessage(kind: kind, timestamp: time))
    }

    private static let sampleTime: Date = {
        var components = DateComponents()
        components.year = 2026
        components.month = 12
        components.day = 15
        components.hour = 16
        components.minute = 30
        components.second = 5
        components.timeZone = .current
        return Calendar(identifier: .gregorian).date(from: components)!
    }()

    func testUserAssistantAndSystemEntries() throws {
        let user = try XCTUnwrap(rendered(.user(text: "你好\n第二行")))
        XCTAssertTrue(user.hasPrefix("## 用户消息 · 2026-12-15 16:30:05\n\n"), user)
        XCTAssertTrue(user.contains("你好\n第二行"), user)
        XCTAssertTrue(user.hasSuffix("\n\n"), user)

        let assistant = try XCTUnwrap(rendered(.assistant(text: "回复内容")))
        XCTAssertTrue(assistant.hasPrefix("## 助手消息 · 2026-12-15 16:30:05\n\n"), assistant)
        XCTAssertTrue(assistant.contains("回复内容"), assistant)

        let system = try XCTUnwrap(rendered(.system(text: "系统提示")))
        XCTAssertTrue(system.hasPrefix("## 系统消息 · 2026-12-15 16:30:05\n\n"), system)
        XCTAssertTrue(system.contains("系统提示"), system)
    }

    func testThinkingIsNotRecorded() {
        XCTAssertNil(rendered(.thinking(text: "内部思考内容")))
    }

    func testToolUseRecordsOnlyVisibleHeaderMachineAndSummary() throws {
        let entry = try XCTUnwrap(rendered(
            .toolUse(id: "call_1", name: "mcp__ada__exec",
                     inputJSON: #"{"machine":"WIN-LA874NJ8C95","command":"echo hi","env":{"A":"B"}}"#),
            at: date(16, 30, 6)))
        XCTAssertTrue(entry.hasPrefix("## 工具调用 · 执行命令 · 2026-12-15 16:30:06\n\n"), entry)
        XCTAssertTrue(entry.contains("机器：WIN-LA874NJ8C95"), entry)
        XCTAssertTrue(entry.contains("echo hi"), entry)
        XCTAssertFalse(entry.contains("\"env\""), "展开详情里的完整参数不应写入日志：\(entry)")
        XCTAssertFalse(entry.contains("```"), entry)
    }

    func testToolResultRecordsOnlyStatus() throws {
        let ok = try XCTUnwrap(rendered(
            .toolResult(id: "c1", name: "mcp__ada__exec", output: "output-body",
                        isError: false, durationMs: 120),
            at: date(16, 30, 7)))
        XCTAssertTrue(ok.hasPrefix("## 工具结果 · 执行命令 · 2026-12-15 16:30:07（完成）"), ok)
        XCTAssertFalse(ok.contains("output-body"), "展开详情里的输出不应写入日志：\(ok)")

        let failed = try XCTUnwrap(rendered(
            .toolResult(id: "c2", name: "mcp__ada__file_read", output: "boom",
                        isError: true, durationMs: nil),
            at: date(16, 30, 8)))
        XCTAssertTrue(failed.contains("工具结果 · 读取文件 · 2026-12-15 16:30:08（失败）"), failed)
        XCTAssertFalse(failed.contains("boom"), failed)
    }

    func testResultEntryMatchesVisibleStatusSummaryCostAndDuration() throws {
        let entry = try XCTUnwrap(rendered(
            .result(summary: "success", costUSD: 0.0123, durationMs: 1234, isError: false),
            at: date(16, 30, 9)))
        XCTAssertTrue(entry.hasPrefix("## 轮次结束 · 2026-12-15 16:30:09\n\n"), entry)
        XCTAssertTrue(entry.contains("本轮完成"), entry)
        XCTAssertTrue(entry.contains("$0.0123"), entry)
        XCTAssertTrue(entry.contains("1.2 秒"), entry)

        let failed = try XCTUnwrap(rendered(
            .result(summary: "error_max_turns", costUSD: nil, durationMs: nil, isError: true),
            at: date(16, 30, 10)))
        XCTAssertTrue(failed.contains("本轮出错"), failed)
        XCTAssertTrue(failed.contains("达到最大轮次限制"), failed)
    }

    func testLongResultSummaryIsLimitedLikeUI() throws {
        let lines = (1...20).map { "第 \($0) 行" }.joined(separator: "\n")
        let entry = try XCTUnwrap(rendered(
            .result(summary: lines, costUSD: nil, durationMs: nil, isError: false)))
        XCTAssertTrue(entry.contains("第 8 行"), entry)
        XCTAssertFalse(entry.contains("第 9 行"), "超过 8 行的摘要默认不在界面展示：\(entry)")
    }
}
