// NewChatSheet.swift
// 新建会话的主机绑定选择（会话级授权范围）。
//
// 交互约定：
// - 列出全局配置中的被控机器（按配置顺序），可多选；
// - 不勾选任何机器 = 本机会话：不加载 ada MCP，不能操作远端主机；
// - 选择一台或多台 = 绑定会话：helper 只接受这些 machine；
// - 绑定在创建时写入会话转录，之后不可更改；已配置机器为空时不会弹出本 sheet，
//   AppState 直接创建本机会话。
//
// 视图只读 AppState 的配置/快照，创建动作交给 AppState。

import SwiftUI
import AdaControllerCore

/// 新建会话时选择绑定主机。
struct NewChatSheet: View {
    @EnvironmentObject private var appState: AppState

    /// 已勾选的机器名。
    @State private var selected: Set<String> = []

    /// 配置中的机器（规范化并去重，保持配置顺序）。
    private var machines: [String] {
        MachineNames.normalized(appState.config.machines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("新建会话")
                    .font(.title2)
                    .bold()
                Text("选择这个会话允许操作的主机；不选择任何主机即为本机会话。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            GroupBox("允许操作的主机") {
                if machines.isEmpty {
                    Text("尚未配置被控机器，将创建本机会话。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(machines, id: \.self) { machine in
                                Toggle(isOn: binding(for: machine)) {
                                    HStack(spacing: 8) {
                                        Text(machine)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer(minLength: 8)
                                        statusLabel(for: machine)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .toggleStyle(.checkbox)
                                .accessibilityLabel("绑定主机 \(machine)")
                            }
                        }
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 240)
                }
            }

            Text("绑定在会话创建后不可更改。本机会话不能操作远端主机；"
                 + "绑定会话的远端工具只会接受列表内的机器。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Text(selectionSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("取消", role: .cancel) {
                    appState.cancelNewChat()
                }
                .keyboardShortcut(.cancelAction)
                Button("新建会话") {
                    appState.createNewChat(
                        boundMachines: machines.filter { selected.contains($0) })
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 460)
        // 每次呈现都从“未选择（本机会话）”开始，避免沿用上次勾选。
        .onAppear { selected.removeAll() }
    }

    /// 勾选状态与 Set 的双向绑定。
    private func binding(for machine: String) -> Binding<Bool> {
        Binding(
            get: { selected.contains(machine) },
            set: { isOn in
                if isOn {
                    selected.insert(machine)
                } else {
                    selected.remove(machine)
                }
            })
    }

    /// 机器在线状态（监控尚未启动时显示“未知”）。
    @ViewBuilder
    private func statusLabel(for machine: String) -> some View {
        let status = appState.snapshot?.machines.first { $0.name == machine }
        HStack(spacing: 5) {
            StatusDot(color: (status?.state ?? .unknown).tint,
                      label: (status?.state ?? .unknown).displayName)
            Text((status?.state ?? .unknown).displayName)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var selectionSummary: String {
        selected.isEmpty
            ? "未选择主机：本机会话"
            : "已选择 \(selected.count) 台主机"
    }
}
