// MessageRowView.swift
// 单条聊天消息的渲染（用户气泡、助手 Markdown、思考块、system、result 摘要）。
//
// 分工：toolUse / toolResult 由 ToolCallCardView 负责，这里对它们返回空视图；
// 其余分支各自排版。助手文本用 AttributedString(markdown:) 渲染（解析失败时
// 回退纯文本），全部文本可选择复制；颜色与字体全部使用系统语义样式。

import SwiftUI
import AdaControllerCore

/// 一条聊天消息的视图。
struct MessageRowView: View {
    let message: ChatMessage
    /// 当前模型名（result 摘要行展示用）；nil 表示 CLI 默认。
    let modelLabel: String?
    /// 当前会话智能体展示名（默认 Claude）。
    var agentName: String = "Claude"

    var body: some View {
        switch message.kind {
        case .user(let text):
            userRow(text)
        case .assistant(let text):
            assistantRow(text)
        case .thinking(let text):
            thinkingRow(text)
        case .system(let text):
            systemRow(text)
        case .result(let summary, let costUSD, let durationMs, let isError):
            resultRow(summary: summary,
                      costUSD: costUSD,
                      durationMs: durationMs,
                      isError: isError)
        case .toolUse, .toolResult:
            // 工具调用统一由 ToolCallCardView 渲染（ChatView 已完成配对）。
            EmptyView()
        }
    }

    // MARK: - 用户消息

    /// 右对齐材质气泡（设计文档 §7.2）。
    private func userRow(_ text: String) -> some View {
        HStack(spacing: 0) {
            Spacer(minLength: 72)
            Text(text)
                .textSelection(.enabled)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.regularMaterial,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    // MARK: - 助手消息

    private func assistantRow(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(agentName, systemImage: "sparkle")
                .font(.caption)
                .foregroundStyle(.secondary)
            renderedMarkdown(text)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Markdown 渲染：支持行内粗体/斜体/代码与换行；解析失败回退纯文本。
    /// .inlineOnlyPreservingWhitespace 保留原始换行，适合聊天文本；
    /// 代码围栏作为等宽文本原样显示（SwiftUI Text 不渲染块级排版意图）。
    private func renderedMarkdown(_ text: String) -> Text {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace)
        if let attributed = try? AttributedString(markdown: text, options: options) {
            return Text(attributed)
        }
        return Text(text)
    }

    // MARK: - 思考块

    /// 默认折叠的思考过程。
    private func thinkingRow(_ text: String) -> some View {
        DisclosureGroup {
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
        } label: {
            Label("思考过程", systemImage: "brain")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.leading, 2)
    }

    // MARK: - system 与 result

    private func systemRow(_ text: String) -> some View {
        HStack {
            Spacer()
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Spacer()
        }
    }

    /// 一轮生成结束的摘要行：状态图标 + 模型/耗时/成本小胶囊 + 摘要文本。
    /// result 事件不携带 token 数，因此只展示 CLI 提供的信息（设计允许缺省）。
    private func resultRow(summary: String,
                           costUSD: Double?,
                           durationMs: Int?,
                           isError: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: isError ? "xmark.circle" : "checkmark.circle")
                    .foregroundStyle(isError ? .red : .green)
                Text(isError ? "本轮出错" : "本轮完成")
                    .font(.caption)
                    .bold()
                if let modelLabel {
                    chip(modelLabel)
                }
                if let duration = DisplayText.duration(durationMs) {
                    chip(duration)
                }
                if let cost = DisplayText.cost(costUSD) {
                    chip(cost)
                }
            }
            Text(DisplayText.resultSummary(summary))
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(8)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.06),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    /// 摘要行里的小胶囊标签。
    private func chip(_ text: String) -> some View {
        Text(text)
            .font(.caption2)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.secondary.opacity(0.12),
                        in: Capsule())
    }
}
