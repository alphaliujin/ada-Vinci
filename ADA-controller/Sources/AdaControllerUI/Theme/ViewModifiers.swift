// ViewModifiers.swift
// 全应用共享的视觉构件与纯展示映射（材质卡片、状态点、横幅、状态文案等）。
//
// 设计要点：
// - 只使用系统语义颜色（.green/.orange/.red/.secondary/Color.accentColor）与
//   系统材质（.regularMaterial/.thinMaterial/.bar），自动适配深色模式与强调色，
//   不出现任何硬编码十六进制颜色；
// - 状态文案/颜色映射集中在此，侧栏、弹层与输入区共享同一套措辞，
//   避免同一状态在不同视图里出现不同说法；
// - DisplayText 提供「格式化 JSON」「按字符数截断」两个纯函数，
//   供权限 sheet、工具卡片与原始事件面板复用，截断逻辑只有一份。

import Foundation
import SwiftUI
import AdaControllerCore

// MARK: - 状态展示映射

extension RelayState {
    /// 中继状态的中文文案（界面统一使用）。
    var displayName: String {
        switch self {
        case .connecting: return "连接中"
        case .connected: return "已连接"
        case .reconnecting: return "重连中"
        case .failed: return "连接失败"
        case .stopped: return "未连接"
        }
    }

    /// 状态点的语义色：绿色可用、橙色过渡中、红色故障、灰色已停止。
    var tint: Color {
        switch self {
        case .connected: return .green
        case .connecting, .reconnecting: return .orange
        case .failed: return .red
        case .stopped: return .secondary
        }
    }
}

extension OnlineState {
    /// 被控机器在线状态的中文文案。
    var displayName: String {
        switch self {
        case .online: return "在线"
        case .offline: return "离线"
        case .unknown: return "未知"
        }
    }

    /// 状态点的语义色：在线绿色、离线红色、未知灰色。
    var tint: Color {
        switch self {
        case .online: return .green
        case .offline: return .red
        case .unknown: return .secondary
        }
    }
}

extension ClaudeProcessState {
    /// 进程状态的中文文案（用于输入区说明与日志）。
    var displayText: String {
        switch self {
        case .idle:
            return "未启动"
        case .starting:
            return "正在启动"
        case .running:
            return "运行中"
        case .stopped(let exitCode):
            if let exitCode {
                return "已结束（退出码 \(exitCode)）"
            }
            return "已结束"
        case .failed:
            return "启动失败"
        }
    }

    /// 是否处于可发送输入的状态。
    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

extension LogLevel {
    /// 日志级别的中文展示名。
    var displayName: String {
        switch self {
        case .debug: return "调试"
        case .info: return "信息"
        case .warn: return "警告"
        case .error: return "错误"
        }
    }
}

/// 日志来源的中文展示名；未收录的来源保持原文。
enum LogSourceDisplay {
    static func zh(_ source: String) -> String {
        switch source {
        case "claude": return "Claude"
        case "claude stderr": return "Claude 错误输出"
        case "relay": return "中继"
        default: return source
        }
    }
}

/// 工具名的中文展示名；未知工具保留原标识符，避免猜测语义。
enum ToolDisplayName {
    static func zh(_ raw: String) -> String {
        let short = raw.hasPrefix("mcp__ada__")
            ? String(raw.dropFirst("mcp__ada__".count))
            : raw
        switch short {
        // ada 远端工具
        case "exec": return "执行命令"
        case "file_read": return "读取文件"
        case "file_write": return "写入文件"
        case "file_edit": return "编辑文件"
        case "file_list": return "列出目录"
        case "file_stat": return "文件信息"
        case "file_delete": return "删除文件"
        case "process_list": return "进程列表"
        case "process_kill": return "结束进程"
        case "system_info": return "系统信息"
        case "system_keep_awake": return "保持唤醒"
        // Claude 本机常用工具
        case "Bash": return "终端命令"
        case "BashOutput": return "命令输出"
        case "KillShell": return "结束命令"
        case "Read": return "读取文件"
        case "Write": return "写入文件"
        case "Edit": return "编辑文件"
        case "MultiEdit": return "批量编辑"
        case "Glob": return "查找文件"
        case "Grep": return "搜索内容"
        case "WebFetch": return "抓取网页"
        case "WebSearch": return "网页搜索"
        case "Task": return "子任务"
        case "TodoWrite": return "任务清单"
        case "NotebookEdit": return "编辑笔记本"
        case "Skill": return "技能"
        case "SlashCommand": return "斜杠命令"
        default: return short
        }
    }
}

// MARK: - 通用构件
/// 纯色状态点；颜色语义由调用方通过 tint 传入。
/// 带 accessibilityLabel，VoiceOver 可读出状态含义（设计文档 §7.4）。
struct StatusDot: View {
    let color: Color
    var label: String = ""

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .accessibilityLabel(label)
    }
}

/// 系统材质卡片：内边距 + 圆角 + .regularMaterial 背景。
/// 侧栏 relay 卡、空态欢迎卡与工具卡片共用。
struct MaterialCard: ViewModifier {
    var cornerRadius: CGFloat = 10

    func body(content: Content) -> some View {
        content
            .padding(10)
            .background(.regularMaterial,
                        in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

extension View {
    /// 便捷入口：`.materialCard()`。
    func materialCard(cornerRadius: CGFloat = 10) -> some View {
        modifier(MaterialCard(cornerRadius: cornerRadius))
    }
}

/// 内联错误/警告横幅：不阻塞界面（设计文档 §7.2「内联错误条」）。
struct InlineBanner: View {
    enum Kind {
        case error
        case warning
        case info

        var tint: Color {
            switch self {
            case .error: return .red
            case .warning: return .orange
            case .info: return .accentColor
            }
        }

        var symbol: String {
            switch self {
            case .error: return "exclamationmark.octagon.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .info: return "info.circle.fill"
            }
        }
    }

    let kind: Kind
    let text: String
    var onDismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: kind.symbol)
                .foregroundStyle(kind.tint)
            Text(text)
                .font(.callout)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("关闭")
            }
        }
        .padding(10)
        .background(kind.tint.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// 流式文本末尾的闪烁光标：用一个不透明度的往返动画模拟打字光标。
struct BlinkingCursor: View {
    @State private var visible = true

    var body: some View {
        Text("▍")
            .foregroundStyle(.secondary)
            .opacity(visible ? 1 : 0)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) {
                    visible = false
                }
            }
            .accessibilityHidden(true)
    }
}

// MARK: - 纯展示工具

/// 视图层共用的文本格式化工具（无状态、纯函数）。
enum DisplayText {
    /// 把一段 JSON 文本格式化为「排序键 + 缩进 + 不转义斜杠」的可读形式。
    /// 解析失败（非 JSON、片段等）时原样返回，绝不抛错。
    static func prettyJSON(_ json: String) -> String {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data,
                                                             options: [.fragmentsAllowed]),
              JSONSerialization.isValidJSONObject(object),
              let pretty = try? JSONSerialization.data(
                  withJSONObject: object,
                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: pretty, encoding: .utf8) else {
            return json
        }
        return text
    }

    /// 按字符数截断用于显示的文本；返回截断后的文本与是否发生了截断。
    /// 默认上限 20,000 字符（设计文档 §7.2 的显示约定）。
    static func truncated(_ text: String, limit: Int = 20_000) -> (text: String, truncated: Bool) {
        guard text.count > limit else { return (text, false) }
        return (String(text.prefix(limit)), true)
    }

    /// 把毫秒格式化为「N.N 秒」；nil 返回 nil。
    static func duration(_ milliseconds: Int?) -> String? {
        guard let milliseconds else { return nil }
        return String(format: "%.1f 秒", Double(milliseconds) / 1000)
    }

    /// 把美元金额格式化为四位小数；nil 返回 nil。
    static func cost(_ usd: Double?) -> String? {
        guard let usd else { return nil }
        return String(format: "$%.4f", usd)
    }

    /// result 事件的已知 subtype 转为中文；模型生成的摘要原样返回。
    static func resultSummary(_ summary: String) -> String {
        switch summary {
        case "success": return "完成"
        case "error_during_execution": return "执行过程中出错"
        case "error_max_turns": return "达到最大轮次限制"
        case "error_max_budget_usd": return "超出预算上限"
        case "error_max_structured_output_retries": return "结构化输出重试次数超限"
        default: return summary
        }
    }
}
