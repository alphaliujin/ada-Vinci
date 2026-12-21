// SidebarView.swift
// 侧栏：relay 状态卡、被控机器、会话列表、日志入口与兼容导入（设计文档 §7.1）。
//
// 结构：
// - List(.sidebar) 三个 Section：
//   1) relay 状态卡（材质卡片 + 状态点 + 地址，点击弹出 RelayStatusView）；
//   2) 被控机器（状态点 + 机器名 + 通道数，分区标题带刷新按钮）；
//   3) 会话（标题 + 相对时间 + 本机/绑定主机，分区标题带新建对话按钮）；
// - 底部 safeAreaInset：日志入口（打开本文件内的 LogsSheet）与导入菜单；
// - 导入结果用本地 alert 呈现（不污染 AppState 的发布状态）。
//
// 全部颜色使用系统语义色/材质，不硬编码颜色。

import SwiftUI
import AppKit
import AdaControllerCore

/// 主窗口侧栏。
struct SidebarView: View {
    @EnvironmentObject private var appState: AppState

    @State private var showRelayPopover = false
    @State private var showLogs = false
    @State private var showDirectConnect = false
    @State private var aliasEditor: AliasEditorContext?
    @State private var alert: SidebarAlert?

    var body: some View {
        List {
            Section {
                relayCard
            }

            Section {
                Button {
                    showDirectConnect = true
                } label: {
                    Label("直连被控机", systemImage: "cable.connector")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("通过 SSH 直连主机；验证成功后加入被控机器列表")
                .accessibilityIdentifier("direct-connect-button")
            }

            Section {
                if machineRows.isEmpty {
                    Text("尚未配置被控机器。可在设置（⌘,）添加机器名，或直连一台主机。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(machineRows, id: \.name) { row in
                        machineRow(row)
                    }
                }
            } header: {
                HStack {
                    Text("被控机器")
                    Spacer()
                    Button {
                        appState.refreshMachines()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("刷新机器在线状态")
                }
            }

            Section {
                if appState.sessions.isEmpty {
                    Text("还没有会话。点击 + 新建对话。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(appState.sessions) { session in
                        sessionRow(session)
                    }
                }
            } header: {
                HStack {
                    Text("会话")
                    Spacer()
                    Button {
                        appState.requestNewChat()
                    } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.borderless)
                    .help("新建对话（⌘N）")
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 12) {
                Button {
                    showLogs = true
                } label: {
                    Label("日志", systemImage: "list.bullet.rectangle")
                }
                .buttonStyle(.borderless)
                .help("查看运行日志")

                Spacer()

                Menu {
                    Button("从 AdaLocal 配置导入…") {
                        runImport { appState.importFromAdaLocal() }
                    }
                    Button("从 ada-vinci 凭据文件导入…") {
                        runImport { appState.importCredentials() }
                    }
                } label: {
                    Label("导入", systemImage: "square.and.arrow.down")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("从既有应用导入中继地址、机器清单与客户端令牌")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)
        }
        .sheet(isPresented: $showLogs) {
            LogsSheet()
                .environmentObject(appState)
        }
        .sheet(isPresented: $showDirectConnect) {
            DirectConnectSheet()
                .environmentObject(appState)
        }
        .sheet(item: $aliasEditor) { context in
            AliasEditorSheet(context: context)
                .environmentObject(appState)
        }
        .alert(alertTitle,
               isPresented: Binding(
                   get: { alert != nil },
                   set: { presented in
                       if !presented { alert = nil }
                   }),
               presenting: alert) { item in
            switch item {
            case .importResult:
                Button("好", role: .cancel) {}
            case .confirmDelete(let name):
                Button("删除", role: .destructive) {
                    Task { await deleteMachine(named: name) }
                }
                Button("取消", role: .cancel) {}
            case .deleteFailed, .aliasFailed:
                Button("好", role: .cancel) {}
            }
        } message: { item in
            Text(alertMessage(item))
        }
    }

    // MARK: - relay 状态卡

    private var relayState: RelayState {
        appState.snapshot?.relay.state ?? .stopped
    }

    private var relayCard: some View {
        Button {
            showRelayPopover = true
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    StatusDot(color: relayState.tint, label: relayState.displayName)
                    Text(relayState.displayName)
                        .font(.headline)
                    Spacer()
                    Image(systemName: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(appState.config.relayURL)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .buttonStyle(.plain)
        .materialCard()
        .popover(isPresented: $showRelayPopover, arrowEdge: .trailing) {
            RelayStatusView()
                .environmentObject(appState)
                .frame(width: 300)
        }
        .accessibilityLabel("中继状态：\(relayState.displayName)，点击查看详情")
    }

    // MARK: - 被控机器

    /// relay 与直连机器的合并状态（各自配置顺序）。
    private var machineRows: [MachineStatus] {
        appState.machines
    }

    private func machineRow(_ row: MachineStatus) -> some View {
        let alias = appState.alias(forMachine: row.name)
        return HStack(spacing: 8) {
            StatusDot(color: row.state.tint, label: row.state.displayName)
            Text(row.label)
                .lineLimit(1)
            if appState.isDirectMachine(row.name) {
                Text("直连")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
            }
            if appState.isDiscoveredMachine(row.name) {
                Text("自动")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
            }
            Spacer()
            if row.channels > 0 {
                Text("\(row.channels) 通道")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Button("重连") {
                appState.reconnectMachine(named: row.name)
            }
            .buttonStyle(.borderless)
            .font(.caption2)
            .help("重新连接 \(row.label)")
            .accessibilityIdentifier("machine-reconnect-\(row.name)")
            Text(row.state.displayName)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .help("\(row.label)：\(row.state.displayName)（右键可设置别名、重连或删除）")
        .contextMenu {
            Button(alias == nil ? "增加别名" : "修改别名") {
                aliasEditor = AliasEditorContext(machineName: row.name,
                                                 currentAlias: alias ?? "")
            }
            if alias != nil {
                Button("恢复原名") {
                    if let error = appState.setMachineAlias(nil, forMachine: row.name) {
                        alert = .aliasFailed(error)
                    }
                }
            }
            Divider()
            Button("重新连接") {
                appState.reconnectMachine(named: row.name)
            }
            if !appState.isDiscoveredMachine(row.name) {
                Divider()
                Button("删除机器…", role: .destructive) {
                    alert = .confirmDelete(row.name)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("机器 \(row.label)，\(row.state.displayName)")
        .accessibilityIdentifier("machine-row-\(row.name)")
    }

    // MARK: - 会话

    private func sessionRow(_ session: ChatSession) -> some View {
        let bindingHelp = session.isLocalSession
            ? "本机会话"
            : "绑定主机：" + appState.bindingDisplayText(session.boundMachines)
        return Button {
            appState.open(session)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(session.title)
                        .lineLimit(1)
                    Text(session.agentKind.displayName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                        .accessibilityIdentifier("session-agent-\(session.id.uuidString.lowercased())")
                }
                HStack(spacing: 4) {
                    Text(Formatters.relativeTime(session.updatedAt))
                    Text("·")
                    Text(session.isLocalSession
                         ? "本机"
                         : appState.bindingDisplayText(session.boundMachines))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(
            appState.activeSession?.id == session.id
                ? Color.accentColor.opacity(0.18)
                : Color.clear
        )
        .help("\(session.title) · \(bindingHelp)")
        .contextMenu {
            Button("删除会话…", role: .destructive) {
                appState.sessionPendingDeletion = session
            }
        }
    }

    // MARK: - 导入与机器操作

    /// 执行一次导入并把结果展示为 alert。
    private func runImport(_ action: () -> String) {
        alert = .importResult(action())
    }

    /// 删除机器并在失败时展示错误（成功由列表刷新体现）。
    private func deleteMachine(named name: String) async {
        if let error = await appState.removeMachine(named: name) {
            alert = .deleteFailed(error)
        }
    }

    private var alertTitle: String {
        switch alert {
        case .importResult: return "导入配置"
        case .confirmDelete: return "删除被控机器？"
        case .deleteFailed: return "删除失败"
        case .aliasFailed: return "设置别名失败"
        case nil: return ""
        }
    }

    private func alertMessage(_ item: SidebarAlert) -> String {
        switch item {
        case .importResult(let message):
            return message
        case .confirmDelete(let name):
            if appState.isDirectMachine(name) {
                return "「\(name)」将从直连列表移除，并删除钥匙串中的密码与主机密钥记录；"
                    + "不可恢复。已创建会话的历史记录不受影响。"
            }
            return "「\(name)」将从机器清单移除；已创建会话的绑定不受影响。"
        case .deleteFailed(let message):
            return message
        case .aliasFailed(let message):
            return message
        }
    }
}

/// 侧栏共用的单一 alert 状态：同一时刻只展示一个弹窗，避免多 alert 互相覆盖。
private enum SidebarAlert: Identifiable {
    case importResult(String)
    case confirmDelete(String)
    case deleteFailed(String)
    case aliasFailed(String)

    var id: String {
        switch self {
        case .importResult(let message): return "import:\(message)"
        case .confirmDelete(let name): return "delete:\(name)"
        case .deleteFailed(let message), .aliasFailed(let message): return "error:\(message)"
        }
    }
}

/// 机器别名编辑上下文。
private struct AliasEditorContext: Identifiable {
    let id = UUID()
    let machineName: String
    let currentAlias: String
}

/// 增加/修改机器别名的弹窗。
private struct AliasEditorSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    let context: AliasEditorContext

    @State private var alias = ""
    @State private var errorText: String?

    private var isEditing: Bool { !context.currentAlias.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isEditing ? "修改别名" : "增加别名")
                .font(.title2)
                .bold()
            Text("主机：\(context.machineName)")
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            TextField("别名（最多 64 个字符）", text: $alias)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("machine-alias-field")
            if let errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("保存") {
                    save()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("machine-alias-save-button")
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear {
            alias = context.currentAlias
        }
    }

    private func save() {
        if let error = appState.setMachineAlias(alias, forMachine: context.machineName) {
            errorText = error
        } else {
            dismiss()
        }
    }
}

// MARK: - 日志面板

/// 侧栏「日志」入口打开的面板：最近的结构化日志（等宽、可选中复制）。
/// 以 private 嵌套在本文件内，避免为单一入口新增文件（任务约定）。
private struct LogsSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("日志")
                    .font(.title3)
                Text("最近 \(appState.logs.count) 条")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("刷新") {
                    appState.reloadLogs()
                }
                Button("关闭") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(14)

            Divider()

            if appState.logs.isEmpty {
                ContentUnavailableView(
                    "暂无日志",
                    systemImage: "text.alignleft",
                    description: Text("应用运行日志会显示在这里。"))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(appState.logs) { entry in
                            logRow(entry)
                        }
                    }
                    .padding(12)
                }
            }
        }
        .frame(width: 720, height: 480)
        .onAppear {
            appState.reloadLogs()
        }
    }

    private func logRow(_ entry: LogEntry) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(Self.timeFormatter.string(from: entry.timestamp))
                .foregroundStyle(.secondary)
            Text("[\(entry.level.displayName)]")
                .foregroundStyle(color(for: entry.level))
            Text("\(LogSourceDisplay.zh(entry.source)):")
                .foregroundStyle(.secondary)
            Text(entry.text)
        }
        .font(.system(.caption, design: .monospaced))
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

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
