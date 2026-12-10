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
    @State private var importMessage: String?
    @State private var showImportAlert = false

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
        .alert("导入配置", isPresented: $showImportAlert) {
            Button("好", role: .cancel) {}
        } message: {
            Text(importMessage ?? "")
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
        HStack(spacing: 8) {
            StatusDot(color: row.state.tint, label: row.state.displayName)
            Text(row.name)
                .lineLimit(1)
            if appState.isDirectMachine(row.name) {
                Text("直连")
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
            Text(row.state.displayName)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .help("\(row.name)：\(row.state.displayName)")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("机器 \(row.name)，\(row.state.displayName)")
        .accessibilityIdentifier("machine-row-\(row.name)")
    }

    // MARK: - 会话

    private func sessionRow(_ session: ChatSession) -> some View {
        let bindingHelp = session.isLocalSession
            ? "本机会话"
            : "绑定主机：" + session.boundMachines.joined(separator: "、")
        return Button {
            appState.open(session)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Text(Formatters.relativeTime(session.updatedAt))
                    Text("·")
                    Text(session.isLocalSession
                         ? "本机"
                         : session.boundMachines.joined(separator: "、"))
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

    // MARK: - 导入

    /// 执行一次导入并把结果展示为 alert。
    private func runImport(_ action: () -> String) {
        importMessage = action()
        showImportAlert = true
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
