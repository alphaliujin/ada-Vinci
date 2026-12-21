// ComposerView.swift
// 输入区：多行编辑器 + 发送/停止按钮 + 状态说明（设计文档 §7.2）。
//
// 交互约定：
// - 编辑器高度随行数在 1–8 行之间增长（按换行与近似折行估算）；
// - 回车直接发送，⇧回车插入换行；输入法组字期间回车先确认候选词；
// - 进程运行中停止按钮为红色，空闲时灰色不可点（interrupt）；
// - 编辑器始终可编辑；进程非 running 或上一轮任务未结束时不可发送（回车按换行处理）；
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

    var body: some View {
        VStack(spacing: 8) {
            HStack(alignment: .bottom, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    editor
                    SessionLogBar(sessionLog: chat.sessionLog)
                }
                actionButtons
            }
            HStack {
                Spacer(minLength: 8)
                explanation
            }
        }
        .padding(12)
        .background(.regularMaterial)
    }

    // MARK: - 编辑器

    /// 输入框始终可编辑；能否发送由会话、进程与轮次状态共同决定。
    private var canSend: Bool {
        appState.activeSession != nil
            && chat.state.isRunning
            && !chat.isTurnActive
            && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
            return chat.isTurnActive
                ? "\(chat.agentDisplayName) 正在执行任务；可先输入，结束后发送"
                : "输入消息，回车发送；⇧回车换行"
        case .starting:
            return "正在启动 \(chat.agentDisplayName)…"
        case .failed, .stopped, .idle:
            return "可先输入；当前会话不可发送"
        }
    }

    private var editor: some View {
        ZStack(alignment: .topLeading) {
            ComposerTextEditor(text: $draft,
                               isEditable: true,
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
                    .foregroundStyle(canSend ? Color.blue : Color.secondary)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!canSend)
            .help("发送（回车；⇧回车换行）")

            // 常驻显示：可中断时红色，空闲时灰色不可点。
            Button {
                // 只中断当前轮次，会话与 claude 子进程保留，可继续发送。
                appState.stopTurn()
            } label: {
                Image(systemName: "stop.circle.fill")
                    .font(.title2)
                    .foregroundStyle(chat.state.isRunning ? Color.red : Color.secondary)
            }
            .buttonStyle(.borderless)
            .disabled(!chat.state.isRunning)
            .help("终止任务：中断当前轮次，不结束会话")
            .accessibilityIdentifier("composer-terminate-button")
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

    /// 裸回车：可发送时发送并吞掉按键；否则交回文本系统插入换行。
    /// 带修饰键的回车（⇧/⌥/⌘/⌃）不会走到这里，由文本系统保留默认换行语义。
    private func handleReturnKey() -> Bool {
        guard canSend else { return false }
        send()
        return true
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
                if chat.isTurnActive {
                    Text("\(chat.agentDisplayName) 正在执行任务；完成或点终止后可发送。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    EmptyView()
                }
            case .starting:
                Label("正在启动 \(chat.agentDisplayName)…", systemImage: "hourglass")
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
                Text("\(chat.agentDisplayName) 尚未启动。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - 会话日志进度条

/// 紧贴输入框下沿的会话日志分片进度条：细线占满输入框宽度，
/// 最右侧是手动保存按钮（保存当前分片并新建分片）。
struct SessionLogBar: View {
    @ObservedObject var sessionLog: SessionLogService

    enum Level: Equatable {
        case normal, warning, critical, overflow
    }

    static func level(for progress: Double) -> Level {
        if progress > 1 { return .overflow }
        if progress >= 0.95 { return .critical }
        if progress >= 0.75 { return .warning }
        return .normal
    }

    static func fillFraction(for progress: Double) -> CGFloat {
        CGFloat(min(max(progress, 0), 1))
    }

    private var color: Color {
        switch Self.level(for: sessionLog.progress) {
        case .normal: return .blue
        case .warning: return .orange
        case .critical: return .red
        case .overflow: return Color(red: 0.55, green: 0, blue: 0)
        }
    }

    private var tooltip: String {
        let bytes = sessionLog.currentFileSize
        let ratio = sessionLog.progress
        let percent = Int((ratio * 100).rounded())
        let name = sessionLog.currentFileURL?.lastPathComponent ?? ""
        return "会话日志：\(bytes) / \(SessionLogService.maxSessionFileBytes) 字节"
            + "（\(percent)%）" + (name.isEmpty ? "" : " · \(name)")
    }

    var body: some View {
        if sessionLog.isActive {
            HStack(spacing: 6) {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule(style: .continuous)
                            .fill(Color.secondary.opacity(0.2))
                        Capsule(style: .continuous)
                            .fill(color)
                            .frame(
                                width: proxy.size.width
                                    * Self.fillFraction(for: sessionLog.progress))
                    }
                }
                .frame(height: 3)
                .help(tooltip)
                .accessibilityElement()
                .accessibilityLabel("会话日志大小")
                .accessibilityValue(tooltip)
                .accessibilityIdentifier("session-log-progress")

                Button {
                    sessionLog.manualRotate()
                } label: {
                    Image(systemName: "square.and.arrow.down")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("保存当前会话文件并新建一个会话文件")
                .accessibilityLabel("保存会话日志并新建文件")
                .accessibilityIdentifier("session-log-save-button")
            }
            .frame(height: 14)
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
struct ComposerTextEditor: NSViewRepresentable {
    @Binding var text: String
    /// 是否允许编辑；输入区始终为 true，发送与否由 ComposerView 控制。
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
        // 只在绑定被外部改写（发送清空、示例填入）时回写；
        // 本地输入尚未异步提交到绑定时，旧绑定值不能覆盖输入框。
        if let external = context.coordinator.externalText(forBinding: text) {
            textView.string = external
            textView.setSelectedRange(NSRange(location: (external as NSString).length, length: 0))
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        private var sync = ComposerDraftSynchronizer(initial: "")
        private var localEditGeneration = 0

        init(text: Binding<String>) {
            self.text = text
        }

        func externalText(forBinding value: String) -> String? {
            guard let external = sync.externalText(forBinding: value) else { return nil }
            localEditGeneration += 1
            return external
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            let value = textView.string
            localEditGeneration += 1
            let generation = localEditGeneration
            // AppKit 在文本存储更新途中同步回调；此时 SwiftUI 可能正处于视图更新，
            // 直接写 @Binding 会触发 “Modifying state during view update”。异步
            // 合并到主队列再写，并跳过内容未变化的重复回调。
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == self.localEditGeneration else { return }
                self.sync.markBindingUpdated(value)
                if self.text.wrappedValue != value {
                    self.text.wrappedValue = value
                }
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

/// 区分“本地输入异步写回绑定”与“绑定被外部改写”：
/// 只有绑定值离开上次已知值时才回写 NSTextView，避免流式刷新用旧草稿覆盖正在输入的内容。
struct ComposerDraftSynchronizer {
    private var lastBindingText: String

    init(initial: String) {
        lastBindingText = initial
    }

    mutating func markBindingUpdated(_ value: String) {
        lastBindingText = value
    }

    mutating func externalText(forBinding value: String) -> String? {
        guard value != lastBindingText else { return nil }
        lastBindingText = value
        return value
    }
}
