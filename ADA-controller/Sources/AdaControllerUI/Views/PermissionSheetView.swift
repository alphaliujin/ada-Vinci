// PermissionSheetView.swift
// 权限确认 sheet（设计文档 §6.7 / §7.2）：材质背景、工具名、格式化入参，
// 以及「拒绝 / 允许一次 / 本会话允许」三个选择。
//
// 键盘约定：
// - 「拒绝」是默认按钮（Return 触发），同时 Esc 也走拒绝（onExitCommand），
//   保证「误按回车/Esc 都不会放行」的安全默认；
// - 入参 JSON 美化后等宽滚动展示，超过 20,000 字符时只显示前缀并注明。

import SwiftUI
import AdaControllerCore

/// 工具调用权限确认 sheet。
struct PermissionSheetView: View {
    let request: PermissionRequest
    /// 用户选择回调；AppState 负责把它转交 PermissionCoordinator。
    let onChoice: (PermissionPromptChoice) -> Void
    /// 当前会话智能体展示名（默认 Claude）。
    var agentName: String = "Claude"

    /// 入参超过展示上限时，必须展开全文后才能批准；否则用户可能对未见的
    /// 后半段（例如被提示注入藏起来的危险命令）签字。
    @State private var showFullInput = false

    /// 美化 + 截断后的入参展示文本。
    private var formattedInput: (text: String, truncated: Bool) {
        DisplayText.truncated(DisplayText.prettyJSON(request.inputJSON))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            let input = formattedInput
            let needsExpansion = input.truncated && !showFullInput
            ScrollView {
                Text(showFullInput ? DisplayText.prettyJSON(request.inputJSON) : input.text)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 120, maxHeight: 260)
            .padding(10)
            .background(Color(nsColor: .textBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.secondary.opacity(0.2))
            )
            if input.truncated {
                HStack(spacing: 8) {
                    Text(showFullInput
                         ? "已显示完整输入。"
                         : "输入较长，仅显示前 20,000 字符。展开全文后才能允许。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if !showFullInput {
                        Button("显示完整输入") { showFullInput = true }
                            .font(.caption2)
                    }
                }
            }

            HStack(spacing: 10) {
                Text("请求时间 \(Formatters.relativeTime(request.requestedAt))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("拒绝") {
                    onChoice(.deny)
                }
                // 拒绝是默认按钮：Return 直接拒绝（安全默认）。
                .keyboardShortcut(.defaultAction)
                .help("拒绝本次调用（Esc 同样拒绝）")

                Button("本会话允许") {
                    onChoice(.allowSession)
                }
                .disabled(needsExpansion)
                .help(needsExpansion ? "请先展开完整输入" : "本会话内该工具不再询问")

                Button("允许一次") {
                    onChoice(.allowOnce)
                }
                .buttonStyle(.borderedProminent)
                .disabled(needsExpansion)
                .help(needsExpansion ? "请先展开完整输入" : "仅允许本次调用")
            }
        }
        .padding(20)
        .frame(width: 520)
        .background(.regularMaterial)
        // Esc 触发 onExitCommand：与「拒绝」按钮同样的安全默认。
        .onExitCommand {
            onChoice(.deny)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.shield")
                .font(.title2)
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(agentName) 请求使用工具")
                    .font(.headline)
                Text(ToolDisplayName.zh(request.toolName))
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
        }
    }
}

/// 直连操作审批：展示目标机器、工具与不可变参数，只允许「允许这一次 / 拒绝」。
/// 参数可能包含待写入内容，完整展示供用户检查；不提供“本会话总是允许”。
struct DirectActionApprovalSheet: View {
    let request: DirectActionRequest
    let onAllow: () -> Void
    let onDeny: () -> Void

    @State private var submitted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "cable.connector.horizontal")
                    .font(.title2)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(request.isRelay ? "确认远程操作" : "确认直连操作")
                        .font(.headline)
                    Text("\(request.machineName) · \(ToolDisplayName.zh(request.tool))")
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
            }

            GroupBox("这次操作会做什么") {
                Text(DirectActionExplanation.explain(tool: request.tool,
                                                     argumentsJSON: request.argumentsText))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .accessibilityIdentifier("direct-explanation")

            GroupBox("操作参数") {
                ScrollView {
                    Text(request.argumentsText)
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(height: 190)
            }

            Text("批准后只会执行这一次、这一个目标和这一份参数；"
                 + "同名机器或修改后的参数都需要重新确认。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Spacer()
                Button("拒绝", role: .cancel) {
                    guard !submitted else { return }
                    submitted = true
                    onDeny()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(submitted)
                .accessibilityIdentifier("direct-deny-button")
                Button("允许这一次") {
                    guard !submitted else { return }
                    submitted = true
                    onAllow()
                }
                .buttonStyle(.borderedProminent)
                .disabled(submitted)
                .accessibilityIdentifier("direct-approve-button")
            }
        }
        .padding(20)
        .frame(width: 540)
        .accessibilityIdentifier("direct-approval-sheet")
    }
}
