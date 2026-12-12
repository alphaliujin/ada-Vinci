// AdvancedSettingsTab.swift
// 设置「高级」页：额外环境变量（值掩码，保存时写入钥匙串）、远程工具确认开关、
// 自定义系统提示、日志查看/导出/数据目录，以及钥匙串真实写读删自检。
//
// 交互约定（任务 15）：
// - 环境变量值用 SecureField 掩码，config.json 只记录键名；
// - 日志来自 AppState.logs（LogStore 快照，入缓冲前已全局掩码密钥），等宽展示；
// - 导出日志走 NSSavePanel，AppState.exportLogs 以 0600 写入；
// - 「验证钥匙串」用专用测试账户写入/读回/删除，覆盖真实 Keychain 冒烟验证；
// - 不显示、不记录任何 token 或环境变量值；日志只记录键名。

import AppKit
import SwiftUI
import UniformTypeIdentifiers
import AdaControllerCore

/// 设置「高级」页。
struct AdvancedSettingsTab: View {
    @Binding var draft: SettingsDraft
    @EnvironmentObject private var appState: AppState

    @State private var verifyingKeychain = false
    @State private var keychainResult: String?
    @State private var exportMessage: String?

    /// 日志查看器最多展示的条数（保持界面轻量；完整日志可导出）。
    private static let logDisplayLimit = 200

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                environmentGroup
                behaviorGroup
                logsGroup
                securityGroup
            }
            .padding(.vertical, 4)
        }
        .onAppear {
            // 进入页面刷新一次日志快照（AppState.logs 是查看器与导出的数据源）。
            appState.reloadLogs()
        }
    }

    // MARK: - 环境变量

    private var environmentGroup: some View {
        GroupBox("额外环境变量") {
            VStack(alignment: .leading, spacing: 8) {
                if draft.environmentEntries.isEmpty {
                    Text("尚未配置。常用于 ANTHROPIC_BASE_URL、网关 API Key 等。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach($draft.environmentEntries) { $entry in
                        HStack(spacing: 8) {
                            TextField("键名", text: $entry.key)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                                .frame(maxWidth: 220)
                            SecureField("值（仅存钥匙串）", text: $entry.value)
                                .textFieldStyle(.roundedBorder)
                            Button {
                                draft.environmentEntries.removeAll { $0.id == entry.id }
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .help("删除该环境变量")
                        }
                    }
                }

                if let error = draft.validation.environmentError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Button("添加变量") {
                    draft.environmentEntries.append(EnvironmentEntry())
                }

                Text("值只写入钥匙串（account claude-environment），config.json 仅记录键名；"
                     + "日志只记录键名。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(6)
        }
    }

    // MARK: - 行为

    private var behaviorGroup: some View {
        GroupBox("行为") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("远程工具调用需逐次确认", isOn: $draft.remoteToolsRequireApproval)
                Text(draft.remoteToolsRequireApproval
                     ? "每次 mcp__ada__* 远程工具调用都会弹出权限确认（本机工具也按 CLI 权限规则询问）：更安全但更慢。"
                     : "远程工具默认自动放行（推荐）：控制端可直接在被控机器上执行操作。")
                    .font(.caption)
                    .foregroundStyle(draft.remoteToolsRequireApproval
                                     ? Color.secondary : Color.orange)

                Divider()

                Text("自定义系统提示（追加到内置提示末尾）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $draft.customSystemPrompt)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 80, maxHeight: 140)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.secondary.opacity(0.25))
                    )
            }
            .padding(6)
        }
    }

    // MARK: - 日志

    private var logsGroup: some View {
        GroupBox("日志") {
            VStack(alignment: .leading, spacing: 8) {
                let displayLogs = Array(appState.logs.suffix(Self.logDisplayLimit))
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(displayLogs) { entry in
                            HStack(alignment: .top, spacing: 6) {
                                Text(Self.timeFormatter.string(from: entry.timestamp))
                                    .foregroundStyle(.secondary)
                                Text("[\(entry.level.displayName)]")
                                    .foregroundStyle(color(for: entry.level))
                                Text("\(LogSourceDisplay.zh(entry.source)): \(entry.text)")
                            }
                            .font(.system(.caption2, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(minHeight: 100, maxHeight: 180)
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                if displayLogs.isEmpty {
                    Text("暂无日志。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 10) {
                    Button("刷新") {
                        appState.reloadLogs()
                    }
                    Button("导出日志…") {
                        exportLogs()
                    }
                    Button("打开数据目录") {
                        appState.openDataDirectory()
                    }
                    Spacer()
                    Text("最近 \(displayLogs.count) 条（已全局掩码密钥）")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if let exportMessage {
                    Text(exportMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .padding(6)
        }
    }

    // MARK: - 安全

    private var securityGroup: some View {
        GroupBox("密钥与安全") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Button("验证钥匙串") {
                        verifyKeychain()
                    }
                    .disabled(verifyingKeychain)
                    .help("写入、读取并删除一个专用测试条目")
                    if verifyingKeychain {
                        ProgressView()
                            .controlSize(.small)
                    }
                    if let keychainResult {
                        Text(keychainResult)
                            .font(.caption)
                            .foregroundStyle(keychainResult.hasPrefix("钥匙串自检通过")
                                             ? .green : .red)
                            .textSelection(.enabled)
                    }
                }
                Text("使用专用测试账户（com.ada-vinci.ADA-controller.keychain-smoke）"
                     + "写入、读回并删除一个随机值，不影响已保存的 token 与环境变量。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(6)
        }
    }

    // MARK: - 动作

    private func verifyKeychain() {
        verifyingKeychain = true
        keychainResult = nil
        Task {
            keychainResult = await appState.verifyKeychain()
            verifyingKeychain = false
        }
    }

    /// 导出日志：NSSavePanel 选目标，AppState 以 0600 写入文本。
    /// 导出内容为 AppState.logs 快照；先触发一次 reloadLogs()，保存面板的模态
    /// 运行循环会让刷新任务完成，保证导出尽量接近最新日志。
    private func exportLogs() {
        appState.reloadLogs()
        let panel = NSSavePanel()
        panel.title = "导出日志"
        panel.nameFieldStringValue = "ada-controller-logs.txt"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try appState.exportLogs(to: url)
            exportMessage = "日志已导出：\(url.path)"
        } catch {
            exportMessage = error.localizedDescription
        }
    }

    // MARK: - 展示辅助

    private func color(for level: LogLevel) -> Color {
        switch level {
        case .debug: return .secondary
        case .info: return .primary
        case .warn: return .orange
        case .error: return .red
        }
    }

    /// 每次构建一个 formatter（DateFormatter 非线程安全，不做全局缓存）。
    private static var timeFormatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }
}
