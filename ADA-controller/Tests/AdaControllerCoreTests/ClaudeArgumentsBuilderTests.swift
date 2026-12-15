// ClaudeArgumentsBuilderTests.swift
// ClaudeArgumentsBuilder 的契约测试。
//
// 覆盖启动参数数组的完整内容与顺序（设计文档 §6.5，CLI 2.1.296 宿主协议）：
// - ask 模式 + model/effort/session-id + 远程工具自动放行：完整数组断言；
// - bypass 模式：--permission-mode bypassPermissions，仍启用 --permission-prompt-tool stdio
//   （控制协议是 interrupt / set_model 的唯一通道）；
// - remoteToolsRequireApproval == true：省略 --allowedTools 与其后的 11 个工具名；
// - inheritUserSettings == false：追加 --setting-sources project；
// - resumeID 优先于 sessionID；空白可选值省略，非空值去首尾空白后原样传入；
// - binary 只作为可执行文件，不出现在参数数组中；
// - remoteToolNames 恰为 11 个 mcp__ada__* 名称；
// - systemPrompt：控制端角色、machine 参数要求、机器清单/未配置提示、
//   自定义提示另起一行。

import Foundation
import XCTest
@testable import AdaControllerCore

final class ClaudeArgumentsBuilderTests: XCTestCase {

    // MARK: - 测试支撑

    private static let mcpConfigPath = "/tmp/ada-controller-tests/mcp/session.json"
    private static let sessionID = "11111111-2222-3333-4444-555555555555"
    private static let binaryPath = "/Applications/ADA-controller.app/Contents/Helpers/claude"

    /// 11 个远程工具名的期望值（与 ToolCatalog 的顺序一致）。
    private static let toolNames = [
        "mcp__ada__exec",
        "mcp__ada__file_read",
        "mcp__ada__file_write",
        "mcp__ada__file_edit",
        "mcp__ada__file_list",
        "mcp__ada__file_stat",
        "mcp__ada__file_delete",
        "mcp__ada__process_list",
        "mcp__ada__process_kill",
        "mcp__ada__system_info",
        "mcp__ada__system_keep_awake",
    ]

    /// 构造测试用启动选项；默认值对应「ask 模式 + model/effort/session-id +
    /// 远程工具自动放行 + 继承用户配置」。
    private func makeOptions(permissionMode: PermissionMode = .ask,
                             remoteToolsRequireApproval: Bool = false,
                             inheritUserSettings: Bool = true,
                             model: String? = "opus",
                             effort: String? = "high",
                             agent: String? = nil,
                             sessionID: String? = ClaudeArgumentsBuilderTests.sessionID,
                             resumeID: String? = nil,
                             machines: [String] = ["win-pc", "mac-mini"],
                             hasDirectMachines: Bool = false,
                             customSystemPrompt: String? = nil) -> ClaudeLaunchOptions {
        ClaudeLaunchOptions(binary: URL(fileURLWithPath: Self.binaryPath),
                            mcpConfigPath: Self.mcpConfigPath,
                            permissionMode: permissionMode,
                            remoteToolsRequireApproval: remoteToolsRequireApproval,
                            inheritUserSettings: inheritUserSettings,
                            model: model,
                            effort: effort,
                            agent: agent,
                            sessionID: sessionID,
                            resumeID: resumeID,
                            machines: machines,
                            hasDirectMachines: hasDirectMachines,
                            customSystemPrompt: customSystemPrompt)
    }

    // MARK: - 完整参数数组

    /// ask 模式：完整 16 段参数，顺序与设计文档一致。
    /// 期望：
    /// -p, --input-format stream-json, --output-format stream-json, --verbose,
    /// --include-partial-messages, --mcp-config <p>, --strict-mcp-config,
    /// --append-system-prompt <prompt>, --permission-mode manual,
    /// --permission-prompts host, --permission-prompt-tool stdio,
    /// --allowedTools <11 tools>, --model opus, --effort high, --session-id <uuid>
    func testAskModeFullArgumentArray() {
        let options = makeOptions()
        let prompt = ClaudeArgumentsBuilder.systemPrompt(for: options)
        let expected = [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--verbose",
            "--include-partial-messages",
            "--mcp-config", Self.mcpConfigPath,
            "--strict-mcp-config",
            "--append-system-prompt", prompt,
            "--permission-mode", "manual",
            "--permission-prompts", "host",
            "--permission-prompt-tool", "stdio",
            "--allowedTools",
        ] + Self.toolNames + [
            "--model", "opus",
            "--effort", "high",
            "--session-id", Self.sessionID,
        ]
        XCTAssertEqual(ClaudeArgumentsBuilder.arguments(for: options), expected)
        // binary 只作为可执行文件，不属于参数数组。
        XCTAssertFalse(expected.contains(options.binary.path))
    }

    /// auto 模式：--permission-mode auto；不是 bypass，仍需控制协议处理剩余询问。
    func testAutoPermissionModeArguments() {
        let options = makeOptions(permissionMode: .auto)
        let arguments = ClaudeArgumentsBuilder.arguments(for: options)
        let index = arguments.firstIndex(of: "--permission-mode")
        XCTAssertEqual(index.map { arguments[$0 + 1] }, "auto")
        XCTAssertTrue(arguments.contains("--permission-prompt-tool"))
    }

    /// bypass 模式：--permission-mode bypassPermissions，但控制协议照常启用；
    /// 否则「终止任务」的 interrupt 无法送达 CLI。
    func testBypassModeFullArgumentArray() {
        let options = makeOptions(permissionMode: .bypass)
        let prompt = ClaudeArgumentsBuilder.systemPrompt(for: options)
        let expected = [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--verbose",
            "--include-partial-messages",
            "--mcp-config", Self.mcpConfigPath,
            "--strict-mcp-config",
            "--append-system-prompt", prompt,
            "--permission-mode", "bypassPermissions",
            "--permission-prompts", "host",
            "--permission-prompt-tool", "stdio",
            "--allowedTools",
        ] + Self.toolNames + [
            "--model", "opus",
            "--effort", "high",
            "--session-id", Self.sessionID,
        ]
        XCTAssertEqual(ClaudeArgumentsBuilder.arguments(for: options), expected)
    }

    /// remoteToolsRequireApproval == true：省略 --allowedTools 与全部 11 个工具名。
    func testRemoteToolsRequireApprovalOmitsAllowedTools() {
        let options = makeOptions(remoteToolsRequireApproval: true)
        let prompt = ClaudeArgumentsBuilder.systemPrompt(for: options)
        let expected = [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--verbose",
            "--include-partial-messages",
            "--mcp-config", Self.mcpConfigPath,
            "--strict-mcp-config",
            "--append-system-prompt", prompt,
            "--permission-mode", "manual",
            "--permission-prompts", "host",
            "--permission-prompt-tool", "stdio",
            "--model", "opus",
            "--effort", "high",
            "--session-id", Self.sessionID,
        ]
        XCTAssertEqual(ClaudeArgumentsBuilder.arguments(for: options), expected)
        XCTAssertFalse(expected.contains("--allowedTools"))
        XCTAssertTrue(Set(expected).isDisjoint(with: Self.toolNames))
    }

    /// 含直连机器时，即使远程工具默认自动放行，也不得下发全局 --allowedTools：
    /// 直连操作必须由 App 逐次批准，不能被 Claude 的工具规则跳过。
    func testDirectMachinesNeverGetBlanketAllowedTools() {
        let options = makeOptions(hasDirectMachines: true)
        let arguments = ClaudeArgumentsBuilder.arguments(for: options)
        XCTAssertFalse(arguments.contains("--allowedTools"),
                       "直连会话不得全局放行 ada 工具")
        XCTAssertTrue(Set(arguments).isDisjoint(with: Self.toolNames))
        let prompt = ClaudeArgumentsBuilder.systemPrompt(for: options)
        XCTAssertTrue(prompt.contains("直连"),
                      "系统提示应说明直连操作需要逐次确认：\(prompt)")
    }

    /// inheritUserSettings == false：追加 --setting-sources project。
    func testIsolationModeAddsSettingSources() {
        let options = makeOptions(inheritUserSettings: false,
                                  model: nil, effort: nil, sessionID: nil)
        let prompt = ClaudeArgumentsBuilder.systemPrompt(for: options)
        let expected = [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--verbose",
            "--include-partial-messages",
            "--mcp-config", Self.mcpConfigPath,
            "--strict-mcp-config",
            "--append-system-prompt", prompt,
            "--permission-mode", "manual",
            "--permission-prompts", "host",
            "--permission-prompt-tool", "stdio",
            "--allowedTools",
        ] + Self.toolNames + [
            "--setting-sources", "project",
        ]
        XCTAssertEqual(ClaudeArgumentsBuilder.arguments(for: options), expected)
    }

    /// agent：非空时追加 --agent（去首尾空白）；nil/空白时不传该参数。
    func testAgentFlagIsTrimmedAndBlankOmitted() {
        let withAgent = makeOptions(model: nil, effort: nil,
                                    agent: "  reviewer  ", sessionID: nil)
        let arguments = ClaudeArgumentsBuilder.arguments(for: withAgent)
        guard let index = arguments.firstIndex(of: "--agent") else {
            return XCTFail("配置了 agent 时应包含 --agent 参数")
        }
        XCTAssertEqual(arguments[index + 1], "reviewer",
                       "agent 名称应去首尾空白后原样传入")

        let blank = ClaudeArgumentsBuilder.arguments(for: makeOptions(agent: "   "))
        XCTAssertFalse(blank.contains("--agent"), "空白 agent 不应传给 CLI")
    }

    /// resumeID 优先于 sessionID：两者同时存在时用 --resume，且不出现 --session-id。
    func testResumeTakesPrecedenceOverSessionID() {
        let options = makeOptions(model: nil, effort: nil,
                                  sessionID: "session-old", resumeID: "resume-abc")
        let prompt = ClaudeArgumentsBuilder.systemPrompt(for: options)
        let expected = [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--verbose",
            "--include-partial-messages",
            "--mcp-config", Self.mcpConfigPath,
            "--strict-mcp-config",
            "--append-system-prompt", prompt,
            "--permission-mode", "manual",
            "--permission-prompts", "host",
            "--permission-prompt-tool", "stdio",
            "--allowedTools",
        ] + Self.toolNames + [
            "--resume", "resume-abc",
        ]
        XCTAssertEqual(ClaudeArgumentsBuilder.arguments(for: options), expected)
        XCTAssertFalse(expected.contains("--session-id"))
        XCTAssertFalse(expected.contains("session-old"))
    }

    // MARK: - 可选值处理

    /// 空白 model/effort/sessionID 一律省略；非空值去首尾空白后传入。
    func testOptionalValuesTrimmedOrOmitted() {
        let blank = makeOptions(model: "   ", effort: "", sessionID: " \n ")
        let blankArguments = ClaudeArgumentsBuilder.arguments(for: blank)
        XCTAssertFalse(blankArguments.contains("--model"))
        XCTAssertFalse(blankArguments.contains("--effort"))
        XCTAssertFalse(blankArguments.contains("--session-id"))
        XCTAssertFalse(blankArguments.contains("--resume"))

        let padded = makeOptions(model: " opus ", effort: " high ",
                                 sessionID: " \(Self.sessionID) ")
        let paddedArguments = ClaudeArgumentsBuilder.arguments(for: padded)
        XCTAssertTrue(paddedArguments.contains("--model"))
        XCTAssertTrue(paddedArguments.contains("opus"))
        XCTAssertTrue(paddedArguments.contains("--effort"))
        XCTAssertTrue(paddedArguments.contains("high"))
        XCTAssertTrue(paddedArguments.contains("--session-id"))
        XCTAssertTrue(paddedArguments.contains(Self.sessionID))
    }

    // MARK: - 远程工具名

    /// remoteToolNames 恰为工具目录中的 11 个名称，顺序一致，统一 mcp__ada__ 前缀。
    func testRemoteToolNames() {
        XCTAssertEqual(ClaudeArgumentsBuilder.remoteToolNames, Self.toolNames)
        XCTAssertEqual(ClaudeArgumentsBuilder.remoteToolNames.count, 11)
        for name in ClaudeArgumentsBuilder.remoteToolNames {
            XCTAssertTrue(name.hasPrefix("mcp__ada__"), "工具名应带 mcp__ada__ 前缀：\(name)")
        }
    }

    // MARK: - 系统提示

    /// 系统提示说明控制端角色、要求远程操作使用 ada MCP 工具并传 machine 参数，
    /// 按配置顺序列出机器；自定义提示另起一行追加在末尾。
    func testSystemPromptListsMachinesAndCustomPrompt() throws {
        let options = makeOptions(machines: ["win-pc", "mac-mini"],
                                  customSystemPrompt: "自定义补充：注意生产环境")
        let prompt = ClaudeArgumentsBuilder.systemPrompt(for: options)

        XCTAssertTrue(prompt.contains("控制端"), "应说明控制端角色：\(prompt)")
        XCTAssertTrue(prompt.contains("ada"), "应说明 ada MCP 工具：\(prompt)")
        XCTAssertTrue(prompt.contains("MCP"), "应说明 MCP 工具：\(prompt)")
        XCTAssertTrue(prompt.contains("machine"), "应要求传入 machine 参数：\(prompt)")
        XCTAssertTrue(prompt.contains("- win-pc"), "应列出机器 win-pc：\(prompt)")
        XCTAssertTrue(prompt.contains("- mac-mini"), "应列出机器 mac-mini：\(prompt)")
        XCTAssertTrue(prompt.contains("只能操作以下机器"),
                      "应说明只允许操作绑定列表：\(prompt)")
        XCTAssertTrue(prompt.contains("绑定列表之外的机器"),
                      "应明确禁止未绑定机器：\(prompt)")

        let winRange = try XCTUnwrap(prompt.range(of: "win-pc"))
        let macRange = try XCTUnwrap(prompt.range(of: "mac-mini"))
        XCTAssertLessThan(winRange.lowerBound, macRange.lowerBound,
                          "机器清单应按配置顺序出现")

        XCTAssertTrue(prompt.hasSuffix("\n自定义补充：注意生产环境"),
                      "自定义提示应另起一行追加在末尾：\(prompt)")
    }

    /// 本机会话：不传 --allowedTools，系统提示明确禁止远程操作。
    func testLocalSessionOmitsAllowedToolsAndDeclaresLocalOnly() {
        let options = makeOptions(machines: [])
        let arguments = ClaudeArgumentsBuilder.arguments(for: options)
        XCTAssertFalse(arguments.contains("--allowedTools"),
                       "本机会话没有 ada MCP，不应全局放行远端工具")
        XCTAssertTrue(Set(arguments).isDisjoint(with: Self.toolNames))

        let prompt = ClaudeArgumentsBuilder.systemPrompt(for: options)
        XCTAssertTrue(prompt.contains("本机会话"), "应明确说明这是本机会话：\(prompt)")
        XCTAssertTrue(prompt.contains("不要尝试远程操作"),
                      "本机会话应禁止远程操作：\(prompt)")
        XCTAssertFalse(prompt.contains("- win-pc"))
    }

    /// 机器清单为空时给出「本机会话」提示，而不是空列表或远端工具说明。
    func testSystemPromptWithNoMachines() {
        let options = makeOptions(machines: [], customSystemPrompt: nil)
        let prompt = ClaudeArgumentsBuilder.systemPrompt(for: options)
        XCTAssertTrue(prompt.contains("本机会话"),
                      "空机器清单应明确为本机会话：\(prompt)")
        XCTAssertTrue(prompt.contains("不要调用任何 ada 远端工具"),
                      "应说明本会话没有远端工具：\(prompt)")
        XCTAssertFalse(prompt.contains("尚未配置被控机器"),
                      "本机会话是主动选择，不应提示去配置机器")
        XCTAssertFalse(prompt.contains("- win-pc"))
        XCTAssertFalse(prompt.hasSuffix("\n"), "无自定义提示时不应有结尾空行")
    }

    /// 系统提示明确告知 machine 可填完整标识、主机名或 IP，
    /// 避免模型把「主机名（私网IP）」展示串拆开后无法命中绑定。
    func testSystemPromptExplainsAcceptedMachineValues() {
        let key = "WIN-LA874NJ8C95（10.67.58.241）"
        let prompt = ClaudeArgumentsBuilder.systemPrompt(
            for: makeOptions(machines: [key]))
        XCTAssertTrue(prompt.contains("- \(key)"), "应按行列出完整标识：\(prompt)")
        XCTAssertTrue(prompt.contains("machine 参数"), "应说明 machine 参数用法：\(prompt)")
        XCTAssertTrue(prompt.contains("完整标识"), "应说明可填完整标识：\(prompt)")
        XCTAssertTrue(prompt.contains("主机名"), "应说明可填主机名：\(prompt)")
        XCTAssertTrue(prompt.contains("IP"), "应说明可填 IP：\(prompt)")
    }

    /// 系统提示要求模型用中文回答，思考过程同样使用中文。
    func testSystemPromptRequestsChineseOutputIncludingThinking() {
        for machines in [["win-pc"], []] {
            let prompt = ClaudeArgumentsBuilder.systemPrompt(
                for: makeOptions(machines: machines))
            XCTAssertTrue(prompt.contains("简体中文"),
                          "应要求使用简体中文：\(prompt)")
            XCTAssertTrue(prompt.contains("思考过程"),
                          "思考过程也应使用中文：\(prompt)")
        }
    }
}
