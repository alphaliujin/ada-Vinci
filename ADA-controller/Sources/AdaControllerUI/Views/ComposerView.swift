// ComposerView.swift
// 输入区：多行编辑器 + 发送/停止按钮 + 模型/effort/关注机器工具条（设计文档 §7.2）。
//
// 交互约定：
// - TextEditor 高度随行数在 1–8 行之间增长（按换行与近似折行估算）；
// - ⌘↩ 发送（按钮 keyboardShortcut），进程运行中额外显示停止按钮（interrupt）；
// - 模型菜单：会话内即时切换（控制通道 set_model）；
// - effort 菜单：标注「下一会话」，写入配置、下次启动生效；
// - 关注机器：从 config.machines 选择，随用户消息写入 CLI；
// - 进程非 running 时编辑器与发送禁用，下方以文案解释原因（不弹阻塞 alert）。

import SwiftUI
import AdaControllerCore

/// 聊天输入区。
struct ComposerView: View {
    @ObservedObject var chat: ChatController
    @EnvironmentObject private var appState: AppState
    @Binding var draft: String

    @FocusState private var isFocused: Bool

    /// 可选模型（与 CLI 常见模型别名一致）。
    private let modelOptions = ["sonnet", "opus", "haiku", "fable"]
    /// effort 取值（与 ConfigStore.validate 允许的集合一致）。
    private let effortOptions = ["low", "medium", "high", "xhigh", "max"]

    var body: some View {
        VStack(spacing: 8) {
            HStack(alignment: .bottom, spacing: 8) {
                editor
                actionButtons
            }
            HStack(spacing: 12) {
                modelMenu
                effortMenu
                focusMenu
                Spacer(minLength: 8)
                explanation
            }
        }
        .padding(12)
        .background(.regularMaterial)
    }

    // MARK: - 编辑器

    private var canType: Bool {
        appState.activeSession != nil && chat.state.isRunning
    }

    private var canSend: Bool {
        canType && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 1–8 行自适应：按换行数与每行约 60 字符的折行数估算，再夹在上下限之间。
    private var editorHeight: CGFloat {
        let lineCounts = draft.components(separatedBy: "\n").map { line -> Int in
            max(1, Int(ceil(Double(line.count) / 60.0)))
        }
        let lines = min(max(lineCounts.reduce(0, +), 1), 8)
        return CGFloat(lines) * 18 + 16
    }

    private var placeholder: String {
        if appState.activeSession == nil {
            return "先新建对话（⌘N）开始"
        }
        switch chat.state {
        case .running:
            return "输入消息，⌘↩ 发送"
        case .starting:
            return "正在启动 Claude…"
        case .failed, .stopped, .idle:
            return "当前会话不可发送"
        }
    }

    private var editor: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $draft)
                .font(.body)
                .scrollContentBackground(.hidden)
                .focused($isFocused)
                .frame(height: editorHeight)
                .disabled(!canType)
            if draft.isEmpty {
                Text(placeholder)
                    .font(.body)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 7)
                    .padding(.leading, 5)
                    .allowsHitTesting(false)
            }
        }
        .padding(6)
        .background(Color(nsColor: .textBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.25))
        )
    }

    // MARK: - 发送/停止

    private var actionButtons: some View {
        VStack(spacing: 6) {
            Button {
                send()
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title2)
                    .foregroundStyle(canSend ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!canSend)
            .help("发送（⌘↩）")

            if chat.state.isRunning {
                Button {
                    appState.stopTurn()
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("停止生成（⌘.）")
            }
        }
        .padding(.bottom, 2)
    }

    private func send() {
        guard canSend else { return }
        // send 返回 true 表示已交给进程：清空草稿；false（进程未运行）时保留文本。
        if appState.send(draft) {
            draft = ""
        }
    }

    // MARK: - 工具条

    private var modelMenu: some View {
        Menu {
            ForEach(modelOptions, id: \.self) { option in
                Button {
                    chat.setModel(option)
                } label: {
                    Label(option, systemImage: chat.model == option ? "checkmark" : "circle")
                }
            }
        } label: {
            Label(chat.model ?? "默认模型", systemImage: "cpu")
                .font(.caption)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(!chat.state.isRunning)
        .help("会话内即时切换模型")
    }

    private var effortMenu: some View {
        Menu {
            Button {
                appState.setEffortForNextSession(nil)
            } label: {
                Label("默认", systemImage: appState.config.effort == nil ? "checkmark" : "circle")
            }
            Divider()
            ForEach(effortOptions, id: \.self) { option in
                Button {
                    appState.setEffortForNextSession(option)
                } label: {
                    Label(option,
                          systemImage: appState.config.effort == option ? "checkmark" : "circle")
                }
            }
        } label: {
            Label("下一会话：\(appState.config.effort ?? "默认")", systemImage: "speedometer")
                .font(.caption)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("思考强度仅对下一会话生效")
    }

    private var focusMenu: some View {
        Menu {
            Button {
                chat.setFocusMachine(nil)
            } label: {
                Label("自动判断", systemImage: chat.focusMachine == nil ? "checkmark" : "circle")
            }
            if !appState.config.machines.isEmpty {
                Divider()
                ForEach(appState.config.machines, id: \.self) { machine in
                    Button {
                        chat.setFocusMachine(machine)
                    } label: {
                        Label(machine,
                              systemImage: chat.focusMachine == machine ? "checkmark" : "circle")
                    }
                }
            }
        } label: {
            Label("关注机器：\(chat.focusMachine ?? "自动")", systemImage: "desktopcomputer")
                .font(.caption)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("在当前消息里提示 Claude 关注的目标机器")
    }

    /// 进程不可发送时的解释文案（running 时留空）。
    @ViewBuilder
    private var explanation: some View {
        if appState.activeSession == nil {
            Text("点击「新建对话」（⌘N）开始")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            switch chat.state {
            case .running:
                EmptyView()
            case .starting:
                Label("正在启动 Claude…", systemImage: "hourglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .stopped:
                Text("会话已结束；新建对话可继续。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .failed(let message):
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .help(message)
            case .idle:
                Text("Claude 尚未启动。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
