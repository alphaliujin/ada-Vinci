// ChatView.swift
// 聊天详情视图：消息流（含工具卡片配对）、流式文本、滚动跟随与「回到最新」。
//
// 布局（设计文档 §7.2）：
// - ScrollView + LazyVStack；底部锚点 + PreferenceKey 测量「是否停在底部」，
//   用户上滚时暂停跟随并显示「回到最新」胶囊；
// - 消息按 DisplayItem 预处理：toolUse 与对应 toolResult 按 id 配对成一张卡片，
//   已被配对的 toolResult 不再单独渲染；孤儿 toolResult（如恢复的历史片段）
//   单独成卡；
// - 空态（无活动会话）显示欢迎卡片与示例；已有会话但消息为空时显示启动状态；
// - 顶部内联横幅展示可操作的错误（例如未登录）；
// - 工具栏提供「原始事件」入口。

import SwiftUI
import AdaControllerCore

/// 聊天详情视图。
struct ChatView: View {
    @ObservedObject var chat: ChatController
    @EnvironmentObject private var appState: AppState

    /// 输入区草稿；由 ChatView 持有以便空态示例一键填入。
    @State private var draft = ""
    @State private var showRawEvents = false
    /// 是否跟随最新消息（用户上滚后置 false）。
    @State private var stickToBottom = true

    private let bottomAnchorID = "chat-bottom-anchor"

    var body: some View {
        VStack(spacing: 0) {
            if let actionableError = chat.actionableError {
                InlineBanner(kind: .warning, text: actionableError) {
                    chat.dismissActionableError()
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
            }

            // 操作失败提示（中断/模型/权限模式未获 CLI 确认）：内联横幅，不阻塞输入。
            if let notice = chat.actionNotice {
                InlineBanner(kind: .warning, text: notice) {
                    chat.dismissActionNotice()
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
            }

            transcript

            Divider()

            ComposerView(chat: chat, draft: $draft)
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                // 常驻按钮：条件插入的 ToolbarItem 在状态变化后可能不会出现在工具栏。
                Button {
                    appState.stopTurn()
                } label: {
                    Label("终止任务", systemImage: "stop.circle")
                }
                .help("终止当前任务：中断本轮执行，会话保持运行")
                .tint(.red)
                .disabled(!chat.state.isRunning)
                .accessibilityIdentifier("terminate-task-button")
            }

            ToolbarItem(placement: .primaryAction) {
                Button {
                    showRawEvents = true
                } label: {
                    Label("原始事件", systemImage: "curlybraces")
                }
                .help("查看 claude 原始事件（最近 500 条）")
                .disabled(chat.rawEvents.isEmpty)
            }

            ToolbarItem(placement: .primaryAction) {
                Button {
                    appState.sessionPendingDeletion = appState.activeSession
                } label: {
                    Label("删除会话", systemImage: "trash")
                }
                .help("删除当前会话（聊天记录将从本机删除，无法恢复）")
                .disabled(appState.activeSession == nil)
            }
        }
        .sheet(isPresented: $showRawEvents) {
            RawEventsView(lines: chat.rawEvents)
        }
        // 空态示例：requestNewChat 先把文本放进 pendingComposerPrefill，
        // 这里消费一次并清空，避免后续会话重复填入。
        .onAppear { consumePendingPrefill() }
        .onChange(of: appState.pendingComposerPrefill) { _, _ in
            consumePendingPrefill()
        }
        .onChange(of: appState.activeSession?.id) { _, _ in
            consumePendingPrefill()
        }
    }

    /// 把待填入文本转成输入区草稿（一次性）。
    ///
    /// 只在选择框已关闭且已有活动会话时消费：新建会话弹出主机选择时，
    /// 文本先留在 pending 中；取消选择会由 AppState 清空，不留下“幽灵草稿”。
    private func consumePendingPrefill() {
        guard !appState.isNewChatPickerPresented,
              appState.activeSession != nil,
              let text = appState.pendingComposerPrefill else { return }
        draft = text
        appState.pendingComposerPrefill = nil
    }

    // MARK: - 消息流

    private var transcript: some View {
        GeometryReader { geometry in
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if appState.activeSession == nil {
                            EmptyStateView(machineStatuses: machineStatuses) { example in
                                appState.requestNewChat(prefill: example)
                            }
                            .frame(maxWidth: .infinity)
                        } else if chat.messages.isEmpty && chat.streamingText.isEmpty {
                            sessionPlaceholder
                        } else {
                            ForEach(displayItems) { item in
                                row(for: item)
                            }
                            streamingRows
                        }

                        // 底部测量锚点：在滚动坐标系里的 maxY 反映距视口底部的距离。
                        Color.clear
                            .frame(height: 1)
                            .id(bottomAnchorID)
                            .background(
                                GeometryReader { anchor in
                                    Color.clear.preference(
                                        key: BottomAnchorPreferenceKey.self,
                                        value: anchor.frame(in: .named("chat-scroll")).maxY)
                                }
                            )
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                }
                .coordinateSpace(name: "chat-scroll")
                .onPreferenceChange(BottomAnchorPreferenceKey.self) { bottomY in
                    // 锚点在视口内（含 48pt 容差）即视为「停在底部」。
                    let nearBottom = bottomY <= geometry.size.height + 48
                    if nearBottom != stickToBottom {
                        stickToBottom = nearBottom
                    }
                }
                .onChange(of: chat.messages.count) { _, _ in
                    scrollToBottom(reader, animated: true)
                }
                .onChange(of: chat.streamingText) { _, _ in
                    scrollToBottom(reader, animated: false)
                }
                .onChange(of: chat.streamingThinking) { _, _ in
                    scrollToBottom(reader, animated: false)
                }
                .onChange(of: appState.activeSession?.id) { _, _ in
                    stickToBottom = true
                    // 等一帧完成布局后再滚动，避免滚到旧的 contentSize。
                    Task { @MainActor in
                        reader.scrollTo(bottomAnchorID, anchor: .bottom)
                    }
                }
                .onAppear {
                    reader.scrollTo(bottomAnchorID, anchor: .bottom)
                }
                .overlay(alignment: .bottom) {
                    if !stickToBottom {
                        Button {
                            stickToBottom = true
                            withAnimation(.easeOut(duration: 0.15)) {
                                reader.scrollTo(bottomAnchorID, anchor: .bottom)
                            }
                        } label: {
                            Label("回到最新", systemImage: "arrow.down.circle.fill")
                                .font(.caption)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(.regularMaterial, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, 10)
                        .help("滚动到最新消息")
                    }
                }
            }
        }
    }

    /// 跟随滚动：仅在「停在底部」时滚动，避免打断用户翻阅历史。
    private func scrollToBottom(_ reader: ScrollViewProxy, animated: Bool) {
        guard stickToBottom else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.15)) {
                reader.scrollTo(bottomAnchorID, anchor: .bottom)
            }
        } else {
            reader.scrollTo(bottomAnchorID, anchor: .bottom)
        }
    }

    /// 逐条渲染预处理后的显示项。
    @ViewBuilder
    private func row(for item: DisplayItem) -> some View {
        switch item.kind {
        case .message(let message):
            MessageRowView(message: message, modelLabel: chat.model,
                           agentName: chat.agentDisplayName)
        case .tool(let toolUse, let result):
            ToolCallCardView(
                toolUse: toolUse,
                result: result,
                elapsedSeconds: progressSeconds(toolUse: toolUse, result: result))
        }
    }

    /// 运行中的工具从 toolProgress 取心跳秒数；已有结果则不再显示进度。
    private func progressSeconds(toolUse: ChatMessage?, result: ChatMessage?) -> Int? {
        guard result == nil else { return nil }
        guard let toolUse,
              case .toolUse(let id, _, _) = toolUse.kind else { return nil }
        return chat.toolProgress[id]
    }

    /// 流式区域：思考缓冲折叠展示；文本缓冲带闪烁光标。
    @ViewBuilder
    private var streamingRows: some View {
        if !chat.streamingThinking.isEmpty {
            DisclosureGroup {
                Text(chat.streamingThinking)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
            } label: {
                Label("思考中…", systemImage: "brain")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        if !chat.streamingText.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(chat.streamingText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                BlinkingCursor()
            }
        }
    }

    // MARK: - 启动状态占位

    @ViewBuilder
    private var sessionPlaceholder: some View {
        VStack(spacing: 10) {
            switch chat.state {
            case .starting:
                ProgressView()
                    .controlSize(.small)
                Text("正在启动 \(chat.agentDisplayName)…")
            case .running:
                ProgressView()
                    .controlSize(.small)
                Text("会话已就绪，输入消息开始。")
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Text(message)
                    .multilineTextAlignment(.center)
            case .stopped:
                Image(systemName: "stop.circle")
                Text("会话已结束。可新建对话（⌘N）继续。")
            case .idle:
                Text("输入消息开始。")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, minHeight: 320)
    }

    // MARK: - 数据装配

    /// 显示项：普通消息，或一张配好结果的工具卡片。
    private struct DisplayItem: Identifiable {
        enum Kind {
            case message(ChatMessage)
            case tool(toolUse: ChatMessage?, result: ChatMessage?)
        }

        let id: UUID
        let kind: Kind
    }

    /// 把消息流预处理成可渲染项：toolUse 与 toolResult 按 id 配对。
    private var displayItems: [DisplayItem] {
        // 1. 收集 tool_use id → 结果消息（同 id 取第一条）。
        var resultByToolID: [String: ChatMessage] = [:]
        for message in chat.messages {
            if case .toolResult(let id, _, _, _, _) = message.kind,
               resultByToolID[id] == nil {
                resultByToolID[id] = message
            }
        }
        // 2. 记录哪些 id 有对应 tool_use（这些 toolResult 折叠进卡片）。
        var useIDs = Set<String>()
        for message in chat.messages {
            if case .toolUse(let id, _, _) = message.kind {
                useIDs.insert(id)
            }
        }
        // 3. 顺序遍历生成显示项。
        var items: [DisplayItem] = []
        for message in chat.messages {
            switch message.kind {
            case .toolUse(let id, _, _):
                items.append(DisplayItem(id: message.id,
                                         kind: .tool(toolUse: message,
                                                     result: resultByToolID[id])))
            case .toolResult(let id, _, _, _, _):
                if useIDs.contains(id) {
                    continue // 已在对应 toolUse 卡片中展示。
                }
                items.append(DisplayItem(id: message.id,
                                         kind: .tool(toolUse: nil, result: message)))
            default:
                items.append(DisplayItem(id: message.id, kind: .message(message)))
            }
        }
        return items
    }

    /// 空态展示的机器状态：优先快照，否则按配置清单展示「未知」。
    private var machineStatuses: [MachineStatus] {
        if let machines = appState.snapshot?.machines, !machines.isEmpty {
            return machines
        }
        return appState.config.machines.map {
            MachineStatus(name: $0, state: .unknown, channels: 0)
        }
    }
}

/// 底部锚点的 maxY（滚动坐标系）测量。
private struct BottomAnchorPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}
