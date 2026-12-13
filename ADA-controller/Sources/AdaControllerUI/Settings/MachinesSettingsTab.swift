// MachinesSettingsTab.swift
// 设置「机器」页：被控机器清单（状态点 + 名称 + 在线状态 + 移除）、
// 添加机器、刷新状态，以及从 AdaLocal 配置 / ada-vinci 凭据文件导入。
//
// 交互约定（任务 15）：
// - 机器清单只改草稿，点「保存」才写入 config.json；
// - 状态点来自 AppState.snapshot（监控快照）；尚无快照时显示「未知」；
// - 导入按钮直接调用 ConfigImporter 读取既有文件，把 relay 地址 / 机器清单 /
//   client token 填入草稿（token 只驻留内存，保存时写入钥匙串），
//   结果文案绝不回显 token 值；
// - 删除按行内按钮完成；添加通过输入框 + 回车/按钮完成。

import SwiftUI
import AdaControllerCore

/// 设置「机器」页。
struct MachinesSettingsTab: View {
    @Binding var draft: SettingsDraft
    @EnvironmentObject private var appState: AppState

    @State private var newMachineName = ""
    @State private var newMachineToken = ""
    @State private var newMachineTokenLabel = ""
    @State private var machineTokenMessage: String?
    @State private var importMessage: String?
    @State private var showDirectConnect = false
    @State private var directPendingDeletion: DirectMachine?
    @State private var directError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                machineListGroup
                machineTokensGroup
                directMachinesGroup
                importGroup
            }
            .padding(.vertical, 4)
        }
        .sheet(isPresented: $showDirectConnect) {
            DirectConnectSheet()
                .environmentObject(appState)
        }
        .alert("删除直连机器？",
               isPresented: Binding(
                   get: { directPendingDeletion != nil },
                   set: { if !$0 { directPendingDeletion = nil } }),
               presenting: directPendingDeletion) { machine in
            Button("删除", role: .destructive) {
                Task {
                    do {
                        try await appState.removeDirectMachine(id: machine.id)
                    } catch {
                        directError = error.localizedDescription
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: { machine in
            Text("「\(machine.name)」将从直连列表移除，并删除钥匙串中的密码；"
                 + "已创建的会话不会改变绑定。")
        }
        .alert("操作失败", isPresented: Binding(
            get: { directError != nil },
            set: { if !$0 { directError = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(directError ?? "")
        }
    }

    // MARK: - 被控端 token

    private var machineTokensGroup: some View {
        GroupBox("被控端 token") {
            VStack(alignment: .leading, spacing: 8) {
                if appState.machineTokens.isEmpty {
                    Text("尚未导入被控端 token；在导入前看不到也无法控制对应机器。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(appState.machineTokens) { token in
                        HStack {
                            Text(token.label)
                            Spacer()
                            Button("移除", role: .destructive) {
                                if let error = appState.removeMachineToken(id: token.id) {
                                    machineTokenMessage = error
                                } else {
                                    machineTokenMessage = nil
                                }
                            }
                        }
                    }
                }

                if let error = appState.machineTokenError ?? machineTokenMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Divider()

                SecureField("粘贴被控端 token（A-...）", text: $newMachineToken)
                    .textFieldStyle(.roundedBorder)
                TextField("标签（可选）", text: $newMachineTokenLabel)
                    .textFieldStyle(.roundedBorder)

                HStack(spacing: 10) {
                    Button("导入") {
                        if let error = appState.importMachineToken(
                            newMachineToken, label: newMachineTokenLabel) {
                            machineTokenMessage = error
                        } else {
                            newMachineToken = ""
                            newMachineTokenLabel = ""
                            machineTokenMessage = nil
                        }
                    }
                    .disabled(newMachineToken
                        .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Text("导入后新会话生效；运行中的会话需重启")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - 直连机器

    private var directMachinesGroup: some View {
        GroupBox("直连机器") {
            VStack(alignment: .leading, spacing: 8) {
                if appState.config.directMachines.isEmpty {
                    Text("尚未添加直连机器。直连不需要中继令牌，"
                         + "登录成功后即可在新建会话中选择。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(appState.config.directMachines) { machine in
                        directMachineRow(machine)
                    }
                }

                Divider()

                HStack {
                    Button("添加直连机器…") {
                        showDirectConnect = true
                    }
                    .accessibilityIdentifier("direct-add-button")
                    Spacer()
                }
            }
            .padding(6)
        }
    }

    private func directMachineRow(_ machine: DirectMachine) -> some View {
        HStack(spacing: 8) {
            StatusDot(color: state(for: machine.name).tint,
                      label: state(for: machine.name).displayName)
            VStack(alignment: .leading, spacing: 1) {
                Text(machine.name)
                    .font(.system(.body, design: .monospaced))
                Text(hostSummary(machine))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Text(machine.usesPassword ? "密码" : "系统 SSH")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Button {
                directPendingDeletion = machine
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .help("删除 \(machine.name)")
            .accessibilityIdentifier("direct-delete-\(machine.name)")
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("直连机器 \(machine.name)，"
                            + "\(state(for: machine.name).displayName)")
        .accessibilityIdentifier("direct-machine-row-\(machine.name)")
    }

    private func hostSummary(_ machine: DirectMachine) -> String {
        let user = machine.user.map { "\($0)@" } ?? ""
        let port = machine.port.map { ":\($0)" } ?? ""
        return user + machine.host + port
    }

    // MARK: - 机器清单

    private var machineListGroup: some View {
        GroupBox("被控机器") {
            VStack(alignment: .leading, spacing: 8) {
                if draft.machines.isEmpty {
                    Text("尚未配置被控机器。在下方添加机器名（例如 win-pc），"
                         + "名称需与 relay 注册名一致。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(draft.machines.indices, id: \.self) { index in
                        machineRow(index: index)
                    }
                }

                if let error = draft.validation.machinesError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Divider()

                HStack(spacing: 8) {
                    TextField("添加机器名（与 relay 注册名一致）", text: $newMachineName)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { addMachine() }
                    Button("添加") {
                        addMachine()
                    }
                    .disabled(newMachineName
                        .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                HStack(spacing: 10) {
                    Button("刷新状态") {
                        appState.refreshMachines()
                    }
                    if let updatedAt = appState.snapshot?.updatedAt {
                        Text("更新于 \(Formatters.relativeTime(updatedAt))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("尚无监控快照（需已保存 token 并连接 relay）")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
            .padding(6)
        }
    }

    private func machineRow(index: Int) -> some View {
        let name = draft.machines[index]
        let machineState = state(for: name)
        return HStack(spacing: 8) {
            StatusDot(color: machineState.tint, label: machineState.displayName)
            Text(name.isEmpty ? "（空）" : name)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(name.isEmpty ? .secondary : .primary)
            Spacer()
            Text(machineState.displayName)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Button {
                guard draft.machines.indices.contains(index) else { return }
                draft.machines.remove(at: index)
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .help("移除 \(name)")
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("机器 \(name)，\(machineState.displayName)")
    }

    /// 机器状态：优先取监控快照中的同名单状态（按去空白后的名字匹配）。
    private func state(for name: String) -> OnlineState {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return appState.machines
            .first(where: { $0.name == trimmed })?.state ?? .unknown
    }

    private func addMachine() {
        let name = newMachineName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        draft.machines.append(name)
        newMachineName = ""
    }

    // MARK: - 导入

    private var importGroup: some View {
        GroupBox("导入") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Button("从 AdaLocal 导入") {
                        importFromAdaLocal()
                    }
                    .help("读取 ~/Library/Application Support/AdaLocal/config.json")
                    Button("从凭据文件导入") {
                        importCredentials()
                    }
                    .help("读取 ~/.config/ada-vinci/relay-credentials.txt 中的 client_token")
                }
                Text("导入结果先填入表单（中继地址 / 机器清单 / 客户端令牌），"
                     + "点「保存」后才生效；token 只写入钥匙串，绝不回显。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if let importMessage {
                    Text(importMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .padding(6)
        }
    }

    private func importFromAdaLocal() {
        do {
            let imported = try ConfigImporter.fromAdaLocal()
            apply(imported, source: "AdaLocal 配置")
        } catch {
            importMessage = "导入失败：\(error.localizedDescription)"
        }
    }

    private func importCredentials() {
        do {
            let imported = try ConfigImporter.fromCredentials()
            apply(imported, source: "ada-vinci 凭据文件")
        } catch {
            importMessage = "导入失败：\(error.localizedDescription)"
        }
    }

    /// 把导入结果合并进草稿：relay 地址/机器清单替换草稿中的对应字段，
    /// token 存为待保存值（importedToken），不进入任何可见文本框。
    private func apply(_ imported: ImportedConfig, source: String) {
        var parts: [String] = []
        if let relayURL = imported.relayURL, !relayURL.isEmpty {
            draft.relayURL = relayURL
            parts.append("中继地址")
        }
        if !imported.machines.isEmpty {
            draft.machines = imported.machines
            parts.append("机器清单（\(imported.machines.count) 台）")
        }
        if let token = imported.clientToken, !token.isEmpty {
            draft.importedToken = token
            parts.append("客户端令牌")
        }
        if parts.isEmpty {
            importMessage = "没有从\(source)中找到可导入的字段"
                + "（中继地址 / 机器清单 / 客户端令牌）。"
        } else {
            importMessage = "已从\(source)导入：\(parts.joined(separator: "、"))。"
                + "点「保存」后生效。"
        }
    }
}
