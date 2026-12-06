// RawEventsView.swift
// 「原始事件」面板：等宽展示最近 500 条解码出的 CLI 流项，支持一键复制。
//
// 用途：当聊天渲染出现异常或需要排查 CLI 协议细节时，查看未经归约的原始载荷。
// 内容在进入 ChatController.rawEvents 前已做密钥掩码与单条截断，可安全展示。

import SwiftUI
import AppKit

/// 原始事件 sheet。
struct RawEventsView: View {
    let lines: [String]
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("原始事件")
                    .font(.title3)
                Text("最近 \(lines.count) 条")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(copied ? "已复制" : "复制全部") {
                    copyAll()
                }
                .disabled(lines.isEmpty)
                Button("关闭") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(14)

            Divider()

            if lines.isEmpty {
                ContentUnavailableView(
                    "暂无原始事件",
                    systemImage: "curlybraces",
                    description: Text("Claude 会话产生的事件会显示在这里。"))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                            Text("\(index + 1)\t\(line)")
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(12)
                }
            }
        }
        .frame(width: 760, height: 520)
    }

    /// 复制全部可见行到系统剪贴板。
    private func copyAll() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(lines.joined(separator: "\n"), forType: .string)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}
