// ClaudeArgumentsBuilder.swift
// 组装 claude CLI 的启动参数与系统提示（纯函数，可单测）。
//
// 依据设计文档 §6.5 与 CLI 2.1.296 的宿主协议：
// - 以 --print + stream-json 输入/输出 + --verbose + --include-partial-messages
//   启动，保证多轮 stdin NDJSON 与增量事件；
// - --mcp-config 指向 App 生成的会话配置，--strict-mcp-config 隔离用户既有 MCP；
// - --append-system-prompt 注入控制端角色、机器清单与自定义提示；
// - 权限：ask→manual、acceptEdits→acceptEdits、bypass→bypassPermissions；
//   --permission-prompts host + --permission-prompt-tool stdio 打开 stdio 控制
//   协议——它是 interrupt / set_model / set_permission_mode 的唯一通道，
//   因此所有权限模式（包括 bypass）都必须启用；远程工具默认以 --allowedTools
//   显式放行，需要逐次确认时不传该参数，交由控制通道询问；
// - 恢复会话时 --resume 优先于 --session-id；
// - 指定自定义 agent 时追加 --agent（覆盖用户设置里的 agent）；
// - 空白可选值一律省略，避免向 CLI 传空参数。
//
// binary 只是进程可执行文件，不进入参数数组。

import Foundation

/// claude 子进程的启动选项。
public struct ClaudeLaunchOptions: Equatable, Sendable {
    /// claude 可执行文件（仅作为进程可执行文件，不出现在参数中）。
    public let binary: URL
    /// `--mcp-config` 指向的会话配置文件路径。
    public let mcpConfigPath: String
    /// 权限模式（映射为 CLI 的 --permission-mode 值）。
    public let permissionMode: PermissionMode
    /// 远程 MCP 工具是否逐次要求确认；false 时用 --allowedTools 自动放行。
    public let remoteToolsRequireApproval: Bool
    /// 是否继承 ~/.claude 用户配置；false 时追加 --setting-sources project。
    public let inheritUserSettings: Bool
    /// 模型名；nil/空白表示使用 CLI 默认。
    public let model: String?
    /// 思考强度（low/medium/high/xhigh/max）；nil/空白表示使用 CLI 默认。
    public let effort: String?
    /// 自定义 agent 名称（--agent）；nil/空白表示使用 CLI 默认或用户设置。
    public let agent: String?
    /// 新会话的 session id；与 resumeID 同时存在时被忽略。
    public let sessionID: String?
    /// 恢复既有会话的 id；非空时优先于 sessionID。
    public let resumeID: String?
    /// 被控机器清单（写入系统提示，按配置顺序展示）。
    public let machines: [String]
    /// 会话是否包含直连机器；true 时禁止全局 --allowedTools，强制逐次审批。
    public let hasDirectMachines: Bool
    /// 追加到系统提示末尾的自定义内容；nil/空白时不追加。
    public let customSystemPrompt: String?

    /// 构造启动选项；除 binary/mcpConfigPath 外均有文档化默认值。
    public init(binary: URL,
                mcpConfigPath: String,
                permissionMode: PermissionMode = .ask,
                remoteToolsRequireApproval: Bool = false,
                inheritUserSettings: Bool = true,
                model: String? = nil,
                effort: String? = nil,
                agent: String? = nil,
                sessionID: String? = nil,
                resumeID: String? = nil,
                machines: [String] = [],
                hasDirectMachines: Bool = false,
                customSystemPrompt: String? = nil) {
        self.binary = binary
        self.mcpConfigPath = mcpConfigPath
        self.permissionMode = permissionMode
        self.remoteToolsRequireApproval = remoteToolsRequireApproval
        self.inheritUserSettings = inheritUserSettings
        self.model = model
        self.effort = effort
        self.agent = agent
        self.sessionID = sessionID
        self.resumeID = resumeID
        self.machines = machines
        self.hasDirectMachines = hasDirectMachines
        self.customSystemPrompt = customSystemPrompt
    }
}

/// 生成 claude CLI 启动参数与系统提示。
public enum ClaudeArgumentsBuilder {

    /// 远程工具名（供 --allowedTools 与测试/文档共用），顺序与 ToolCatalog 一致。
    public static let remoteToolNames: [String] = ToolCatalog.tools.map {
        "mcp__ada__\($0.name)"
    }

    /// 生成完整的启动参数数组（顺序即 CLI 参数顺序，见设计文档 §6.5）。
    public static func arguments(for options: ClaudeLaunchOptions) -> [String] {
        var arguments = [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--verbose",
            "--include-partial-messages",
            "--mcp-config", options.mcpConfigPath,
            "--strict-mcp-config",
            "--append-system-prompt", systemPrompt(for: options),
            "--permission-mode", options.permissionMode.cliValue,
            "--permission-prompts", "host",
            // bypass 不会发权限询问，但控制协议仍是 interrupt 的唯一通道。
            "--permission-prompt-tool", "stdio",
        ]
        // 远程工具默认自动放行；需要逐次确认时省略，由控制通道询问用户。
        // 含直连机器时一律省略：直连操作必须由 App 逐次批准，不能被工具规则跳过。
        // 本机会话不加载 ada MCP，也就不传这些工具名（避免无意义的全局放行）。
        if !options.remoteToolsRequireApproval
            && !options.hasDirectMachines
            && !MachineNames.normalized(options.machines).isEmpty {
            arguments.append("--allowedTools")
            arguments.append(contentsOf: remoteToolNames)
        }
        // 隔离模式：只加载项目级设置，不继承用户级插件/权限规则。
        if !options.inheritUserSettings {
            arguments += ["--setting-sources", "project"]
        }
        if let model = nonEmpty(options.model) {
            arguments += ["--model", model]
        }
        if let effort = nonEmpty(options.effort) {
            arguments += ["--effort", effort]
        }
        if let agent = nonEmpty(options.agent) {
            arguments += ["--agent", agent]
        }
        // 恢复既有会话时 --resume 优先于 --session-id。
        if let resume = nonEmpty(options.resumeID) {
            arguments += ["--resume", resume]
        } else if let session = nonEmpty(options.sessionID) {
            arguments += ["--session-id", session]
        }
        return arguments
    }

    /// 追加到 CLI 的系统提示：控制端角色、会话绑定范围、远程工具使用要求，
    /// 以及用户自定义提示。绝不包含 token 等敏感值。
    ///
    /// 本机会话（绑定列表为空）会明确告知模型没有远端工具：这是提示词层的
    /// 第二道约束，真正的硬约束是空 MCP 配置与 helper 的允许列表。
    public static func systemPrompt(for options: ClaudeLaunchOptions) -> String {
        let machines = MachineNames.normalized(options.machines)
        // 界面统一用中文：回复与思考过程都要求简体中文，代码/命令等保持原样。
        var lines = ["始终使用简体中文回复，包括思考过程；"
                     + "代码、命令、路径与专有名词保持原样。"]
        if machines.isEmpty {
            lines += [
                "你是 ADA 控制端的本地 AI 助手。",
                "本会话未绑定任何被控机器（本机会话）：只能使用本机工具完成任务，"
                    + "不要尝试远程操作，也不要调用任何 ada 远端工具（本会话未提供这些工具）。",
            ]
        } else {
            lines += [
                "你是 ADA 控制端的 AI 助手，负责帮助用户安全地远程操作被控机器。",
                "所有远程操作必须使用 ada 的 MCP 工具（mcp__ada__*，例如 mcp__ada__exec、"
                    + "mcp__ada__file_read），并在参数中显式提供 machine 指定目标机器；"
                    + "不要假设本机就是目标机器。",
                "本会话绑定的被控机器（只能操作以下机器）：",
            ]
            lines.append(contentsOf: machines.map { "- \($0)" })
            lines.append("machine 参数可直接复制上面每行 `- ` 后的完整标识；"
                         + "也可以只填其中的主机名或括注的 IP，大小写不敏感。")
            lines.append("不要尝试操作绑定列表之外的机器；这些机器对本会话不可用。")
            if options.hasDirectMachines {
                lines.append("其中直连机器的每次操作都会在 App 中请求用户确认；"
                             + "用户未批准时工具调用会被拒绝，不要绕过该确认。")
            }
        }
        if let custom = nonEmpty(options.customSystemPrompt) {
            lines.append(custom)
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - 私有实现

    /// 去首尾空白；nil 或空白返回 nil（调用方据此省略该参数）。
    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
