// AgentPromptBuilder.swift
// 共用智能体上下文文本构造：系统提示（Claude / Hermes）与关注机器前缀。
//
// Claude 分支与既有 ClaudeArgumentsBuilder.systemPrompt 逐字节一致；
// Hermes 分支语义一致，但远程工具描述不写死 mcp__ada__* 前缀（不同 Hermes
// 实现会给编辑器 MCP 工具起不同名字，例如 mcp__editor_ada_<hash>__exec）。

import Foundation

/// 构造各智能体共用的上下文文本。
public enum AgentPromptBuilder {

    /// 生成会话系统提示/首轮上下文块。
    public static func systemPrompt(agent: AgentKind,
                                    boundMachines: [String],
                                    hasDirectMachines: Bool,
                                    customSystemPrompt: String?) -> String {
        let machines = MachineNames.normalized(boundMachines)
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
                remoteToolsLine(for: agent),
                "本会话绑定的被控机器（只能操作以下机器）：",
            ]
            lines.append(contentsOf: machines.map { "- \($0)" })
            lines.append("machine 参数可直接复制上面每行 `- ` 后的完整标识；"
                         + "也可以只填其中的主机名或括注的 IP，大小写不敏感。")
            lines.append("不要尝试操作绑定列表之外的机器；这些机器对本会话不可用。")
            if hasDirectMachines {
                lines.append("其中直连机器的每次操作都会在 App 中请求用户确认；"
                             + "用户未批准时工具调用会被拒绝，不要绕过该确认。")
            }
        }
        if let custom = nonEmpty(customSystemPrompt) {
            lines.append(custom)
        }
        return lines.joined(separator: "\n")
    }

    /// 关注机器前缀：非空机器时拼「[控制端上下文] 当前关注机器：<machine>\n\n」。
    public static func focusPrefixedText(_ text: String, focusMachine: String?) -> String {
        guard let machine = focusMachine?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !machine.isEmpty else {
            return text
        }
        return "[控制端上下文] 当前关注机器：\(machine)\n\n" + text
    }

    // MARK: - 私有实现

    private static func remoteToolsLine(for agent: AgentKind) -> String {
        switch agent {
        case .claude:
            return "所有远程操作必须使用 ada 的 MCP 工具（mcp__ada__*，例如 mcp__ada__exec、"
                + "mcp__ada__file_read），并在参数中显式提供 machine 指定目标机器；"
                + "不要假设本机就是目标机器。"
        case .hermes:
            return "所有远程操作必须使用 ada 的远程 MCP 工具（工具名以 mcp__ 开头且包含 ada，"
                + "例如 exec、file_read、file_stat 等），并在参数中显式提供 machine 指定目标机器；"
                + "不要假设本机就是目标机器。"
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
