// ClaudeEnvironmentTests.swift
// ClaudeEnvironment 的契约测试。
//
// 覆盖嵌套 Claude 会话环境变量的剔除规则：
// - 丢弃键名恰为 CLAUDECODE 或带 CLAUDE_CODE_ 前缀的变量；
// - 其余变量原样保留（包括 PATH 与空值）；
// - 相似但不匹配的键名（CLAUDE、MY_CLAUDECODE、小写、CLAUDECODE_X、
//   不带下划线的 CLAUDE_CODE）不被误删；
// - 返回新字典，不改动入参。

import Foundation
import XCTest
@testable import AdaControllerCore

final class ClaudeEnvironmentTests: XCTestCase {

    /// 典型嵌套会话环境：CLAUDECODE 与 CLAUDE_CODE_* 全部剔除，PATH 保留。
    func testDropsNestedClaudeVariables() {
        let input = [
            "CLAUDECODE": "1",
            "CLAUDE_CODE_SESSION_ID": "x",
            "CLAUDE_CODE_ENTRYPOINT": "cli",
            "PATH": "/bin",
        ]
        XCTAssertEqual(ClaudeEnvironment.sanitized(input), ["PATH": "/bin"])
    }

    /// 相似键名不误删：仅精确匹配 CLAUDECODE 或 CLAUDE_CODE_ 前缀才剔除。
    func testKeepsLookalikeKeys() {
        let input = [
            "CLAUDECODE_EXTRA": "1",   // 不等于 CLAUDECODE
            "MY_CLAUDECODE": "1",      // 只是后缀相同
            "claudecode": "1",         // 大小写不同
            "CLAUDE": "1",
            "CLAUDE_CODE": "1",        // 缺少结尾下划线，不算前缀匹配
            "ANTHROPIC_BASE_URL": "https://gateway.example",
        ]
        let expected = input
        XCTAssertEqual(ClaudeEnvironment.sanitized(input), expected)

        // 带结尾下划线的 CLAUDE_CODE_ 仍按前缀剔除。
        let prefixed = ["CLAUDE_CODE_": "1", "HOME": "/Users/test"]
        XCTAssertEqual(ClaudeEnvironment.sanitized(prefixed), ["HOME": "/Users/test"])
    }

    /// 空值变量原样保留（只按键名过滤，不看值）。
    func testKeepsEmptyValues() {
        let input = ["EMPTY_VALUE": "", "CLAUDECODE": ""]
        XCTAssertEqual(ClaudeEnvironment.sanitized(input), ["EMPTY_VALUE": ""])
    }

    /// 返回新字典，调用后入参保持不变。
    func testDoesNotMutateInput() {
        let input = ["CLAUDECODE": "1", "PATH": "/bin"]
        let output = ClaudeEnvironment.sanitized(input)
        XCTAssertEqual(output, ["PATH": "/bin"])
        XCTAssertEqual(input, ["CLAUDECODE": "1", "PATH": "/bin"],
                       "sanitized 不应改动入参")
    }

    /// 空字典返回空字典。
    func testEmptyInput() {
        XCTAssertEqual(ClaudeEnvironment.sanitized([:]), [String: String]())
    }
}
