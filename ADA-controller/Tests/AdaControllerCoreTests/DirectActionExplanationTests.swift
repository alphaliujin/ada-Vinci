// DirectActionExplanationTests.swift
// 直连审批解释文案的契约测试：每种工具用一句中文说明「要做什么」，
// 解析失败时回退为工具名，绝不崩溃。

import Foundation
import XCTest
@testable import AdaControllerCore

final class DirectActionExplanationTests: XCTestCase {

    private func explain(_ tool: String, _ json: String) -> String {
        DirectActionExplanation.explain(tool: tool, argumentsJSON: json)
    }

    func testExecExplainsCommandAndWorkingDirectory() {
        let text = explain("exec", #"{"machine":"x","command":"ls -la /tmp","cwd":"/root"}"#)
        XCTAssertTrue(text.contains("执行"), text)
        XCTAssertTrue(text.contains("ls -la /tmp"), text)
        XCTAssertTrue(text.contains("/root"), text)
    }

    func testFileReadAndListExplainPath() {
        XCTAssertTrue(explain("file_read", #"{"path":"/etc/hosts"}"#)
            .contains("/etc/hosts"))
        XCTAssertTrue(explain("file_list", #"{"path":"/var/log"}"#)
            .contains("/var/log"))
    }

    func testFileWriteShowsPath() {
        let text = explain("file_write", #"{"path":"/tmp/a.txt","data":"aGk="}"#)
        XCTAssertTrue(text.contains("/tmp/a.txt"), text)
    }

    func testFileEditShowsReplacement() {
        let text = explain("file_edit",
                           #"{"path":"/tmp/a.txt","oldText":"旧内容","newText":"新内容"}"#)
        XCTAssertTrue(text.contains("/tmp/a.txt"), text)
        XCTAssertTrue(text.contains("旧内容"), text)
        XCTAssertTrue(text.contains("新内容"), text)
    }

    func testDeleteAndKillCallOutDestructiveEffect() {
        XCTAssertTrue(explain("file_delete", #"{"path":"/tmp/a.txt"}"#).contains("删除"))
        XCTAssertTrue(explain("process_kill", #"{"pid":4321}"#).contains("4321"))
    }

    func testProcessListAndSystemInfo() {
        XCTAssertTrue(explain("process_list", "{}").contains("进程"))
        XCTAssertTrue(explain("system_info", "{}").contains("系统"))
    }

    func testSystemKeepAwakeExplainsActions() {
        let on = explain("system_keep_awake", #"{"action":"on","durationSec":60}"#)
        XCTAssertTrue(on.contains("保持"), on)
        XCTAssertTrue(on.contains("60"), on)
        XCTAssertTrue(explain("system_keep_awake", #"{"action":"off"}"#).contains("停止"))
        XCTAssertTrue(explain("system_keep_awake", #"{"action":"wake"}"#).contains("唤醒"))
        XCTAssertTrue(explain("system_keep_awake", #"{"action":"status"}"#).contains("状态"))
    }

    /// 未知工具与非法参数都必须给出可读回退，不能为空或崩溃。
    func testUnknownToolAndInvalidJSONFallBack() {
        let unknown = explain("some_custom_tool", #"{"a":1}"#)
        XCTAssertTrue(unknown.contains("some_custom_tool"), unknown)
        XCTAssertTrue(unknown.contains("参数"), unknown)

        let invalid = explain("exec", "not json")
        XCTAssertFalse(invalid.isEmpty)
        XCTAssertTrue(invalid.contains("exec"), invalid)
    }

    /// 超长命令只显示前缀，避免审批窗口被刷屏。
    func testLongCommandIsTruncated() {
        let command = String(repeating: "a", count: 500)
        let text = explain("exec", #"{"command":"\#(command)"}"#)
        XCTAssertLessThan(text.count, 300, "解释文案应截断超长命令")
        XCTAssertTrue(text.contains("…"), text)
    }
}
