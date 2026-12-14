// ToolCallCardView.swift
// 工具调用卡片：图标/名称/目标机器/参数摘要 + 可展开的参数与输出。
//
// 数据来源（设计文档 §7.2）：
// - toolUse 消息提供 id/name/inputJSON；toolResult（按 id 配对）提供输出与错误标记；
// - 运行中（尚无结果）用 ChatController.toolProgress 的心跳显示已用秒数；
// - 输入与输出均等宽展示、可选中复制；输出超过 20,000 字符时默认截断，
//   提供「展开全部」开关；
// - 远程 exec 且带 command 参数时提供「复制命令」。
//
// 全部解析都以可选绑定进行，外部 JSON 绝不强制解包。

import SwiftUI
import AppKit
import AdaControllerCore

/// 一张工具调用卡片。
struct ToolCallCardView: View {
    /// 对应的 toolUse 消息（孤儿 toolResult 时为 nil）。
    let toolUse: ChatMessage?
    /// 配对到的 toolResult 消息（尚未完成时为 nil）。
    let result: ChatMessage?
    /// 运行中的心跳秒数（tool_progress）。
    let elapsedSeconds: Int?

    @State private var expanded = false
    @State private var showFullOutput = false
    @State private var copied = false

    /// 输出默认展示上限（字符）。
    private let outputDisplayLimit = 20_000

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if let summary {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
            if expanded {
                expandedContent
            }
            footer
        }
        .padding(12)
        .background(.thinMaterial,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.15))
        )
    }

    // MARK: - 头部

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: iconName)
                .foregroundStyle(Color.accentColor)
            Text(displayName)
                .font(.callout)
                .bold()
                .lineLimit(1)
            if let machine {
                Text(machine)
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
                    .help("目标机器：\(machine)")
            }
            Spacer()
            statusView
        }
    }

    /// 运行/完成/失败状态指示。
    @ViewBuilder
    private var statusView: some View {
        if result != nil {
            if isError {
                Label("失败", systemImage: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            } else {
                Label("完成", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
        } else if let elapsedSeconds {
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.small)
                Text("运行中 · \(elapsedSeconds) 秒")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.small)
                Text("等待结果…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - 展开内容

    @ViewBuilder
    private var expandedContent: some View {
        if let inputJSON {
            sectionLabel("参数")
            Text(DisplayText.prettyJSON(inputJSON))
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color(nsColor: .textBackgroundColor),
                            in: RoundedRectangle(cornerRadius: 6))
        }
        if let output {
            sectionLabel(isError ? "错误输出" : "输出")
            let truncated = DisplayText.truncated(output, limit: outputDisplayLimit)
            Text(showFullOutput ? output : truncated.text)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(isError ? .red : .primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color(nsColor: .textBackgroundColor),
                            in: RoundedRectangle(cornerRadius: 6))
            if truncated.truncated && !showFullOutput {
                Text("输出较长，仅显示前 \(outputDisplayLimit) 字符。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        } else {
            sectionLabel("输出")
            Text("工具尚未返回结果。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    // MARK: - 底部操作

    private var footer: some View {
        HStack(spacing: 10) {
            Button(expanded ? "收起" : "展开详情") {
                withAnimation(.easeInOut(duration: 0.15)) {
                    expanded.toggle()
                }
            }
            .buttonStyle(.borderless)
            .font(.caption)

            if expanded {
                if let output, DisplayText.truncated(output, limit: outputDisplayLimit).truncated,
                   !showFullOutput {
                    Button("展开全部（\(output.count) 字符）") {
                        showFullOutput = true
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                if let copyText {
                    Button(copied ? "已复制" : (copyLabel)) {
                        copyToPasteboard(copyText)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
            }

            Spacer()
        }
    }

    // MARK: - 数据提取

    /// 工具调用的稳定 id（优先取 toolUse，回退 toolResult）。
    private var toolID: String? {
        if let toolUse, case .toolUse(let id, _, _) = toolUse.kind {
            return id
        }
        if let result, case .toolResult(let id, _, _, _, _) = result.kind {
            return id
        }
        return nil
    }

    /// 完整工具名（如 mcp__ada__exec）；未知时为 nil。
    private var rawToolName: String? {
        if let toolUse, case .toolUse(_, let name, _) = toolUse.kind {
            return name
        }
        if let result, case .toolResult(_, let name, _, _, _) = result.kind {
            return name
        }
        return nil
    }

    /// 工具名的中文展示名；去掉 mcp__ada__ 前缀后按内置映射显示。
    private var displayName: String {
        guard let rawToolName else { return "工具调用" }
        return ToolDisplayName.zh(rawToolName)
    }

    private var inputJSON: String? {
        if let toolUse, case .toolUse(_, _, let json) = toolUse.kind {
            return json
        }
        return nil
    }

    private var output: String? {
        if let result, case .toolResult(_, _, let text, _, _) = result.kind {
            return text
        }
        return nil
    }

    private var isError: Bool {
        if let result, case .toolResult(_, _, _, let error, _) = result.kind {
            return error
        }
        return false
    }

    /// 从入参 JSON 解析目标机器（ada 工具的 machine 参数）。
    private var machine: String? {
        guard let inputJSON,
              let data = inputJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data,
                                                             options: [.fragmentsAllowed]),
              let dictionary = object as? [String: Any] else { return nil }
        return dictionary["machine"] as? String
    }

    /// 一行参数摘要：exec 取 command，文件类工具取 path，其它回退第一个字段。
    private var summary: String? {
        guard let inputJSON,
              let data = inputJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data,
                                                             options: [.fragmentsAllowed]),
              let dictionary = object as? [String: Any] else { return nil }
        let preferredKeys = ["command", "path", "paths", "pattern", "dial_addr"]
        for key in preferredKeys {
            if let value = dictionary[key] as? String, !value.isEmpty {
                return value
            }
            if let values = dictionary[key] as? [Any], !values.isEmpty {
                let joined = values.compactMap { $0 as? String }.joined(separator: ", ")
                if !joined.isEmpty { return joined }
            }
        }
        // 回退：按键名排序后取第一个可读值。
        for key in dictionary.keys.sorted() {
            if let value = dictionary[key] as? String, !value.isEmpty {
                return "\(key): \(value)"
            }
        }
        return nil
    }

    /// 复制内容：exec 优先复制命令本身，否则复制输出。
    private var copyText: String? {
        if let inputJSON,
           let data = inputJSON.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data,
                                                          options: [.fragmentsAllowed]),
           let dictionary = object as? [String: Any],
           let command = dictionary["command"] as? String,
           !command.isEmpty {
            return command
        }
        return output
    }

    /// 复制按钮文案：有命令时「复制命令」，否则「复制输出」。
    private var copyLabel: String {
        if let inputJSON,
           let data = inputJSON.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data,
                                                          options: [.fragmentsAllowed]),
           let dictionary = object as? [String: Any],
           dictionary["command"] is String {
            return "复制命令"
        }
        return "复制输出"
    }

    /// SF Symbol 图标：按工具名映射，未知回退通用工具图标。
    private var iconName: String {
        switch displayName {
        case "exec":
            return "terminal"
        case "file_read":
            return "doc.text"
        case "file_write":
            return "square.and.pencil"
        case "file_edit":
            return "pencil.line"
        case "file_list":
            return "folder"
        case "file_stat":
            return "info.circle"
        case "file_delete":
            return "trash"
        case "process_list":
            return "list.bullet"
        case "process_kill":
            return "xmark.octagon"
        case "system_info":
            return "desktopcomputer"
        // iconName 的 switch 对象是中文 displayName，需按中文展示名匹配。
        case "保持唤醒":
            return "sun.max"
        default:
            return "wrench.and.screwdriver"
        }
    }

    /// 写入系统剪贴板并短暂显示「已复制」。
    private func copyToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}
