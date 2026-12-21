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
    /// 所选智能体；每次呈现重置为配置的默认值。
    @State private var selectedAgent: AgentKind = .claude

    /// 可选主机：relay 在前、直连在后；直连带稳定 UUID。
    private struct MachineOption: Identifiable {
        let name: String
        let label: String
        let directID: UUID?
        var id: String { name }
        var isDirect: Bool { directID != nil }
    }

    private var options: [MachineOption] {
        var seen = Set<String>()
        return appState.machines.compactMap { status in
            guard seen.insert(status.name).inserted else { return nil }
            let direct = appState.config.directMachines.first { $0.name == status.name }
            return MachineOption(name: status.name, label: status.label, directID: direct?.id)
        }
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

            GroupBox("智能体") {
                Picker("智能体", selection: $selectedAgent) {
                    ForEach(AgentKind.allCases, id: \.self) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("pick-agent")
                .padding(6)
            }

            GroupBox("允许操作的主机") {
                if options.isEmpty {
                    Text("尚未配置被控机器，将创建本机会话。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(options) { option in
                                Toggle(isOn: binding(for: option.name)) {
                                    HStack(spacing: 8) {
                                        Text(option.label)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Text(option.isDirect ? "直连" : "中继")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(.quaternary, in: Capsule())
                                        Spacer(minLength: 8)
                                        statusLabel(for: option.name)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .toggleStyle(.checkbox)
                                .accessibilityLabel("绑定主机 \(option.label)")
                                .accessibilityIdentifier("pick-machine-\(option.name)")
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
                    let selectedOptions = options.filter { selected.contains($0.name) }
                    var bindings: [String: UUID] = [:]
                    for option in selectedOptions {
                        if let id = option.directID { bindings[option.name] = id }
                    }
                    appState.createNewChat(
                        boundMachines: selectedOptions.map(\.name),
                        directBindings: bindings,
                        agent: selectedAgent)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 460)
        // 每次呈现都从“未选择（本机会话）”与默认智能体开始，避免沿用上次选择。
        .onAppear {
            selected.removeAll()
            selectedAgent = appState.config.defaultAgent
        }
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
        let status = appState.machines.first { $0.name == machine }
        HStack(spacing: 5) {
            StatusDot(color: (status?.state ?? .unknown).tint,
                      label: (status?.state ?? .unknown).displayName)
            Text((status?.state ?? .unknown).displayName)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var selectionSummary: String {
        let base = selected.isEmpty
            ? "未选择主机：本机会话"
            : "已选择 \(selected.count) 台主机"
        return "\(base) · \(selectedAgent.displayName)"
    }
}
