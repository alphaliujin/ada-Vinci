// AgentPromptBuilderTests.swift
// AgentPromptBuilder 的提示文本与焦点前缀契约测试。

import Foundation
import XCTest
@testable import AdaControllerCore

final class AgentPromptBuilderTests: XCTestCase {

    func testClaudeLocalPromptMentionsLocalOnly() {
        let prompt = AgentPromptBuilder.systemPrompt(
            agent: .claude, boundMachines: [], hasDirectMachines: false, customSystemPrompt: nil)
        XCTAssertTrue(prompt.hasPrefix("始终使用简体中文回复"))
        XCTAssertTrue(prompt.contains("本会话未绑定任何被控机器（本机会话）"))
        XCTAssertFalse(prompt.contains("mcp__ada__*"))
    }

    func testClaudeBoundPromptKeepsMcpAdaWording() {
        let prompt = AgentPromptBuilder.systemPrompt(
            agent: .claude, boundMachines: ["win-pc"], hasDirectMachines: false,
            customSystemPrompt: "自定义提示")
        XCTAssertTrue(prompt.contains("mcp__ada__*，例如 mcp__ada__exec、mcp__ada__file_read）"))
        XCTAssertTrue(prompt.contains("- win-pc"))
        XCTAssertTrue(prompt.hasSuffix("自定义提示"))
    }

    func testHermesBoundPromptAvoidsHardcodedPrefix() {
        let prompt = AgentPromptBuilder.systemPrompt(
            agent: .hermes, boundMachines: ["win-pc", "vps"], hasDirectMachines: true,
            customSystemPrompt: "   ")
        XCTAssertTrue(prompt.contains("始终使用简体中文回复"))
        XCTAssertTrue(prompt.contains("包含 ada"))
        XCTAssertTrue(prompt.contains("mcp__"))
        XCTAssertFalse(prompt.contains("mcp__ada__*"))
        XCTAssertTrue(prompt.contains("- win-pc\n- vps"))
        XCTAssertTrue(prompt.contains("直连机器"))
        XCTAssertFalse(prompt.hasSuffix("   "))
    }

    func testHermesLocalPromptMentionsLocalOnly() {
        let prompt = AgentPromptBuilder.systemPrompt(
            agent: .hermes, boundMachines: ["  "], hasDirectMachines: false, customSystemPrompt: nil)
        XCTAssertTrue(prompt.contains("本会话未绑定任何被控机器（本机会话）"))
    }

    func testFocusPrefixAppliedOnlyWhenMachineNonEmpty() {
        XCTAssertEqual(AgentPromptBuilder.focusPrefixedText("hi", focusMachine: " win-pc "),
                       "[控制端上下文] 当前关注机器：win-pc\n\nhi")
        XCTAssertEqual(AgentPromptBuilder.focusPrefixedText("hi", focusMachine: "   "), "hi")
        XCTAssertEqual(AgentPromptBuilder.focusPrefixedText("hi", focusMachine: nil), "hi")
    }
}
