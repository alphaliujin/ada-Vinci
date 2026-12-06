// UserTurnEncoderTests.swift
// UserTurnEncoder 的契约测试。
//
// 覆盖：
// - line 输出为 NDJSON：一条完整 JSON 加结尾换行；
// - 解码后的对象恰为
//   {"type":"user","message":{"role":"user","content":[{"type":"text","text":"..."}]},
//    "parent_tool_use_id":null}；
// - focusMachine 非空（去空白后）时给用户文本加
//   "[控制端上下文] 当前关注机器：<machine>\n\n" 前缀；
// - focusMachine 为空/空白时不加前缀。

import Foundation
import XCTest
@testable import AdaControllerCore

final class UserTurnEncoderTests: XCTestCase {

    // MARK: - 测试支撑

    /// 断言 Data 以换行结尾，返回去掉结尾换行后的 JSON 对象。
    private func decodeLine(_ data: Data,
                            file: StaticString = #filePath,
                            line: UInt = #line) throws -> [String: Any] {
        XCTAssertEqual(data.last, 0x0A, "NDJSON 行必须以换行结尾", file: file, line: line)
        let body = Data(data.dropLast())
        let object = try JSONSerialization.jsonObject(with: body)
        return try XCTUnwrap(object as? [String: Any], "行内容应为 JSON 对象",
                             file: file, line: line)
    }

    /// 提取用户消息中的文本内容（content 只有单个 text 块）。
    private func decodedText(_ data: Data) throws -> String? {
        let object = try decodeLine(data)
        let message = try XCTUnwrap(object["message"] as? [String: Any])
        let content = try XCTUnwrap(message["content"] as? [[String: Any]])
        return content.first?["text"] as? String
    }

    // MARK: - 精确 JSON

    /// 无关注机器时，解码后的 JSON 与任务简报给出的对象完全一致。
    func testLineEncodesExactUserMessage() throws {
        let data = try UserTurnEncoder.line(text: "列出进程", focusMachine: nil)
        let object = try decodeLine(data)

        XCTAssertEqual(Set(object.keys), ["type", "message", "parent_tool_use_id"],
                       "顶层字段恰为 type/message/parent_tool_use_id")
        XCTAssertEqual(object["type"] as? String, "user")

        let message = try XCTUnwrap(object["message"] as? [String: Any])
        XCTAssertEqual(Set(message.keys), ["role", "content"])
        XCTAssertEqual(message["role"] as? String, "user")

        let content = try XCTUnwrap(message["content"] as? [[String: Any]])
        XCTAssertEqual(content.count, 1)
        XCTAssertEqual(content[0]["type"] as? String, "text")
        XCTAssertEqual(content[0]["text"] as? String, "列出进程")

        XCTAssertTrue(object["parent_tool_use_id"] is NSNull,
                      "parent_tool_use_id 必须为 JSON null")

        // 与任务简报给出的完整 JSON 做深比较。
        let expected: [String: Any] = [
            "type": "user",
            "message": [
                "role": "user",
                "content": [["type": "text", "text": "列出进程"]],
            ],
            "parent_tool_use_id": NSNull(),
        ]
        XCTAssertEqual(NSDictionary(dictionary: object), NSDictionary(dictionary: expected))
    }

    /// messageObject 直接返回与 line 相同的对象结构（不含换行）。
    func testMessageObjectShape() throws {
        let object = UserTurnEncoder.messageObject(text: "查看磁盘", focusMachine: nil)
        let expected: [String: Any] = [
            "type": "user",
            "message": [
                "role": "user",
                "content": [["type": "text", "text": "查看磁盘"]],
            ],
            "parent_tool_use_id": NSNull(),
        ]
        XCTAssertEqual(NSDictionary(dictionary: object), NSDictionary(dictionary: expected))
    }

    // MARK: - 关注机器前缀

    /// focusMachine 非空时文本前加控制端上下文前缀。
    func testFocusMachinePrefix() throws {
        let data = try UserTurnEncoder.line(text: "列出进程", focusMachine: "win-pc")
        let text = try XCTUnwrap(try decodedText(data))
        XCTAssertEqual(text, "[控制端上下文] 当前关注机器：win-pc\n\n列出进程")
    }

    /// 机器名去首尾空白后再拼接前缀。
    func testFocusMachineTrimmed() throws {
        let data = try UserTurnEncoder.line(text: "列出进程", focusMachine: "  win-pc \n")
        let text = try XCTUnwrap(try decodedText(data))
        XCTAssertEqual(text, "[控制端上下文] 当前关注机器：win-pc\n\n列出进程")
    }

    /// 空串或纯空白 focusMachine 视为未关注机器，不加前缀。
    func testEmptyFocusMachineAddsNoPrefix() throws {
        for focus in ["", "   ", "\n\t"] {
            let data = try UserTurnEncoder.line(text: "列出进程", focusMachine: focus)
            let text = try XCTUnwrap(try decodedText(data))
            XCTAssertEqual(text, "列出进程",
                           "focusMachine「\(focus)」不应加前缀")
        }
    }
}
