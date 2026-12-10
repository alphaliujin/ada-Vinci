// ComposerView.swift
// 输入区：多行编辑器 + 发送/停止按钮 + 模型/effort/关注机器工具条（设计文档 §7.2）。
//
// 交互约定：
// - 编辑器高度随行数在 1–8 行之间增长（按换行与近似折行估算）；
// - 回车直接发送，⇧回车插入换行；输入法组字期间回车先确认候选词；
// - 进程运行中额外显示停止按钮（interrupt）；
// - 模型菜单：会话内即时切换（控制通道 set_model）；
// - effort 菜单：标注「下一会话」，写入配置、下次启动生效；
// - 关注机器：从当前会话的绑定列表选择，随用户消息写入 CLI；
//   本机会话不显示可选主机，也不能指定远端机器；
// - 进程非 running 时编辑器与发送禁用，下方以文案解释原因（不弹阻塞 alert）。
//
// 编辑器为何不用 SwiftUI TextEditor：TextEditor 把裸 Return 直接交给底层
// NSTextView 的按键绑定，`.onKeyPress` 无法稳定拦截；包装 NSTextView 后可在
// keyDown 阶段先于文本系统处理 Return，行为确定且不影响输入法组字。

import SwiftUI
import AppKit
import AdaControllerCore

/// 聊天输入区。
struct ComposerView: View {
    @ObservedObject var chat: ChatController
    @EnvironmentObject private var appState: AppState
    @Binding var draft: String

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
            return "输入消息，回车发送；⇧回车换行"
        case .starting:
            return "正在启动 Claude…"
        case .failed, .stopped, .idle:
            return "当前会话不可发送"
        }
    }

    private var editor: some View {
        ZStack(alignment: .topLeading) {
            ComposerTextEditor(text: $draft,
                               isEditable: canType,
                               onSubmit: handleReturnKey)
                .frame(height: editorHeight)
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
            .help("发送（回车；⇧回车换行）")

            if chat.state.isRunning {
                Button {
                    // bypassPermissions 下 CLI 不启用 stdio 控制协议，interrupt 可能
                    // 不生效；停止按钮直接终止子进程，保证一定能停下来。
                    appState.terminateTask()
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.red)
                }
                .buttonStyle(.borderless)
                .help("终止任务：停止 Claude 子进程（可重新打开会话重试）")
                .accessibilityIdentifier("composer-terminate-button")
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

    /// 裸回车：能发送就发送并吞掉按键；草稿为空时也吞掉，避免插入空行。
    /// 带修饰键的回车（⇧/⌥/⌘/⌃）不会走到这里，由文本系统保留默认换行语义。
    private func handleReturnKey() -> Bool {
        if canSend {
            send()
        }
        return true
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

    @ViewBuilder
    private var focusMenu: some View {
        let machines = MachineNames.normalized(appState.activeSession?.boundMachines ?? [])
        if machines.isEmpty {
            Label("本机会话", systemImage: "laptopcomputer")
                .font(.caption)
                .foregroundStyle(.secondary)
                .help("本会话未绑定被控机器，不能操作远端主机")
        } else {
            Menu {
                Button {
                    chat.setFocusMachine(nil)
                } label: {
                    Label("自动判断", systemImage: chat.focusMachine == nil ? "checkmark" : "circle")
                }
                Divider()
                ForEach(machines, id: \.self) { machine in
                    Button {
                        chat.setFocusMachine(machine)
                    } label: {
                        Label(machine,
                              systemImage: chat.focusMachine == machine ? "checkmark" : "circle")
                    }
                }
            } label: {
                Label("关注机器：\(chat.focusMachine ?? "自动")", systemImage: "desktopcomputer")
                    .font(.caption)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("在当前消息里提示 Claude 关注的目标机器（仅限已绑定的主机）")
        }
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

// MARK: - 输入区编辑器

/// 包装 NSTextView 的多行编辑器：裸回车发送，⇧回车换行。
///
/// - keyDown 先于文本系统拿到 Return：无修饰键且不在输入法组字中
///   （hasMarkedText）时调用 onSubmit，返回 true 即吞掉按键，不再插入换行；
/// - 带修饰键的 Return 与组字中的 Return 全部交回文本系统，保留原生语义；
/// - 滚动视图在 layout 中把文本视图宽度对齐可见区、高度至少铺满可见区，
///   点击编辑框任意位置都能聚焦（与 SwiftUI TextEditor 的行为一致）。
private struct ComposerTextEditor: NSViewRepresentable {
    @Binding var text: String
    /// 进程非 running 时设为 false（不可编辑）。
    var isEditable: Bool
    /// 返回 true 表示按键已处理，不再插入换行。
    var onSubmit: @MainActor () -> Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = SubmitOnReturnTextView(frame: .zero)
        textView.delegate = context.coordinator
        textView.font = .preferredFont(forTextStyle: .body)
        textView.textColor = .textColor
        textView.insertionPointColor = .textColor
        textView.drawsBackground = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.focusRingType = .none
        textView.textContainerInset = NSSize(width: 0, height: 6)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0,
                                                       height: CGFloat.greatestFiniteMagnitude)
        textView.setAccessibilityLabel("消息输入框")
        textView.onSubmit = onSubmit

        let scrollView = ComposerScrollView(frame: .zero)
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? SubmitOnReturnTextView else { return }
        context.coordinator.text = $text
        textView.onSubmit = onSubmit
        textView.isEditable = isEditable
        // 只在外部改动草稿（发送清空、示例填入）时回写，避免打断正在输入的光标。
        if textView.string != text {
            textView.string = text
            textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>

        init(text: Binding<String>) {
            self.text = text
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            let value = textView.string
            // AppKit 在文本存储更新途中同步回调；此时 SwiftUI 可能正处于视图更新，
            // 直接写 @Binding 会触发 “Modifying state during view update”。异步
            // 合并到主队列再写，并跳过内容未变化的重复回调。
            DispatchQueue.main.async { [weak self] in
                guard let self, self.text.wrappedValue != value else { return }
                self.text.wrappedValue = value
            }
        }
    }

    /// 在按键绑定之前截获裸 Return；其余情况保持 NSTextView 的原生行为。
    final class SubmitOnReturnTextView: NSTextView {
        var onSubmit: (@MainActor () -> Bool)?

        override func keyDown(with event: NSEvent) {
            let isReturn = event.keyCode == 36 || event.keyCode == 76
            let modifiers: NSEvent.ModifierFlags = [.shift, .option, .command, .control]
            if isReturn,
               event.modifierFlags.intersection(modifiers).isEmpty,
               !hasMarkedText(),
               onSubmit?() == true {
                return
            }
            super.keyDown(with: event)
        }
    }

    /// 让文本视图随滚动视图布局：宽度跟随可见区，高度不小于可见区。
    final class ComposerScrollView: NSScrollView {
        override func layout() {
            super.layout()
            guard let textView = documentView else { return }
            let visibleSize = contentSize
            var frame = textView.frame
            var changed = false
            if abs(frame.width - visibleSize.width) > 0.5 {
                frame.size.width = visibleSize.width
                changed = true
            }
            if frame.height < visibleSize.height {
                frame.size.height = visibleSize.height
                changed = true
            }
            if changed {
                textView.frame = frame
            }
            (textView as? NSTextView)?.minSize = NSSize(width: 0, height: visibleSize.height)
        }
    }
}
