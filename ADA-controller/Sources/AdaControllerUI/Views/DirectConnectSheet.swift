// DirectConnectSheet.swift
// 直连被控机登录表单。
//
// 交互约定：
// - 名称默认取主机，可修改；主机必填；
// - 认证方式二选一：系统 SSH（ssh-agent / ~/.ssh/config / 身份文件）或密码；
// - 「连接并添加」先验证 SSH，成功才持久化；失败保留表单并就地展示错误；
// - 首次连接由 App 展示主机指纹，用户确认后才信任（由 AppState 的验证器实现）；
// - 界面与错误文案绝不回显密码。

import SwiftUI
import AdaControllerCore

struct DirectConnectSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    private enum AuthMode: String, CaseIterable, Identifiable {
        case systemSSH = "系统 SSH"
        case password = "密码"

        var id: String { rawValue }
    }

    @State private var name = ""
    @State private var host = ""
    @State private var port = "22"
    @State private var user = ""
    @State private var identityFile = ""
    @State private var authMode: AuthMode = .systemSSH
    @State private var password = ""
    @State private var isConnecting = false
    @State private var errorText: String?
    /// 首次连接待确认的主机身份；用户确认后才写入 known_hosts。
    @State private var pendingIdentities: [HostIdentity] = []
    @State private var pendingMachine: DirectMachine?
    @State private var pendingSecret: String?
    @State private var showFingerprintAlert = false
    /// 正在展示的是「主机密钥已变化」的替换确认。
    @State private var fingerprintIsReplacement = false
    /// 正在进行的验证/登记任务；取消或关闭表单时一并取消。
    @State private var verifyTask: Task<Void, Never>?
    /// 自动跟随主机名的名称；用户手动改名后不再覆盖。
    @State private var autoName = ""

    private var trimmedHost: String {
        host.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSubmit: Bool {
        guard !isConnecting, !trimmedHost.isEmpty else { return false }
        if authMode == .password, password.isEmpty { return false }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("直连被控机")
                    .font(.title2)
                    .bold()
                Text("通过 SSH 直接连接主机；验证成功后加入「被控机器」，不经过 relay。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            GroupBox("连接信息") {
                VStack(alignment: .leading, spacing: 10) {
                    labeledField("名称", text: $name,
                                 prompt: "用于会话绑定与工具参数（默认为主机名）",
                                 identifier: "direct-name-field")
                    labeledField("主机", text: $host,
                                 prompt: "主机名或 IP",
                                 identifier: "direct-host-field")
                    labeledField("端口", text: $port,
                                 prompt: "默认 22",
                                 identifier: "direct-port-field")
                    labeledField("用户名", text: $user,
                                 prompt: "留空使用系统 ssh 默认值",
                                 identifier: "direct-user-field")
                    Picker("认证方式", selection: $authMode) {
                        ForEach(AuthMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("direct-auth-picker")

                    if authMode == .systemSSH {
                        labeledField("身份文件", text: $identityFile,
                                     prompt: "可选；留空使用 ssh-agent / ~/.ssh/config",
                                     identifier: "direct-identity-field")
                    } else {
                        HStack {
                            Text("密码")
                                .frame(width: 70, alignment: .leading)
                            SecureField("SSH 密码（只存钥匙串）", text: $password)
                                .textFieldStyle(.roundedBorder)
                                .accessibilityIdentifier("direct-password-field")
                        }
                    }
                }
                .padding(6)
            }

            if let errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("direct-error-text")
            }

            Text("首次连接会显示主机密钥指纹，确认后写入应用自有的 known_hosts；"
                 + "密钥变化时会拒绝连接。密码只保存在钥匙串。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                if isConnecting {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在验证 SSH…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("direct-verifying")
                }
                Spacer()
                Button("取消") {
                    cancelVerification()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("direct-cancel-button")
                Button("连接并添加") {
                    submit()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit)
                .accessibilityIdentifier("direct-submit-button")
            }
        }
        .padding(20)
        .frame(width: 500)
        .onAppear {
            if name.isEmpty { name = trimmedHost }
        }
        .onDisappear {
            cancelVerification()
        }
        .onChange(of: host) { _, newValue in
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty || name == autoName {
                name = trimmed
                autoName = trimmed
            }
        }
        .alert(fingerprintIsReplacement ? "主机密钥已变化" : "确认主机指纹",
               isPresented: $showFingerprintAlert) {
            Button("取消", role: .cancel) {
                resetPendingTrust()
            }
            Button(fingerprintIsReplacement ? "更新指纹并连接" : "信任并连接") {
                confirmFingerprintsAndAdd()
            }
        } message: {
            Text(fingerprintMessage)
        }
    }

    // MARK: - 组件

    private func labeledField(_ title: String, text: Binding<String>,
                              prompt: String, identifier: String) -> some View {
        HStack {
            Text(title)
                .frame(width: 70, alignment: .leading)
            TextField(prompt, text: text)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier(identifier)
        }
    }

    // MARK: - 提交

    private func submit() {
        guard canSubmit else { return }
        errorText = nil

        let portText = port.trimmingCharacters(in: .whitespacesAndNewlines)
        var portNumber: Int?
        if !portText.isEmpty {
            guard let parsed = Int(portText), (1...65535).contains(parsed) else {
                errorText = "端口无效：请填写 1...65535 之间的数字，或留空使用默认值。"
                return
            }
            portNumber = parsed
        }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let machine = DirectMachine(
            name: trimmedName.isEmpty ? trimmedHost : trimmedName,
            host: trimmedHost,
            port: portNumber,
            user: nonEmpty(user),
            identityFile: nonEmpty(identityFile),
            usesPassword: authMode == .password)
        let secret = authMode == .password ? password : nil

        isConnecting = true
        verifyTask = Task {
            do {
                try Task.checkCancellation()
                let identities = try await appState.pendingDirectHostIdentities(for: machine)
                try Task.checkCancellation()
                if identities.isEmpty {
                    try await appState.addDirectMachine(machine, password: secret)
                    try Task.checkCancellation()
                    dismiss()
                } else {
                    pendingIdentities = identities
                    pendingMachine = machine
                    pendingSecret = secret
                    fingerprintIsReplacement = false
                    isConnecting = false
                    showFingerprintAlert = true
                }
            } catch is CancellationError {
                // 用户取消：不落盘、不提示错误（registrar 也会在写入前检查取消）。
            } catch DirectLoginError.hostKeyConflict {
                // 已记录的指纹与主机当前指纹不一致：重新扫描并让用户显式确认替换。
                do {
                    let identities = try await appState.pendingDirectHostIdentities(
                        for: machine, replacingStored: true)
                    try Task.checkCancellation()
                    guard !identities.isEmpty else {
                        errorText = "主机密钥已变化，但无法重新获取新指纹：请检查主机与端口。"
                        isConnecting = false
                        return
                    }
                    pendingIdentities = identities
                    pendingMachine = machine
                    pendingSecret = secret
                    fingerprintIsReplacement = true
                    isConnecting = false
                    showFingerprintAlert = true
                } catch is CancellationError {
                    // 用户取消。
                } catch {
                    errorText = error.localizedDescription
                    isConnecting = false
                }
            } catch {
                errorText = error.localizedDescription
                isConnecting = false
            }
        }
    }

    /// 指纹弹窗正文：首次信任与「密钥已变化」两种语境。
    private var fingerprintMessage: String {
        let lines = pendingIdentities.map { "\($0.keyType)  \($0.fingerprint)" }
        if fingerprintIsReplacement {
            return (["主机「\(trimmedHost)」当前指纹与已记录的不一致。"] + lines
                + ["请确认这确实是目标主机（例如服务器重装或更换）；"
                   + "确认后会替换旧记录并重新连接。"])
                .joined(separator: "\n")
        }
        return (["首次连接到 \(trimmedHost)，请核对主机指纹："] + lines
            + ["确认后写入应用自有的 known_hosts；指纹变化时将拒绝连接。"])
            .joined(separator: "\n")
    }

    private func confirmFingerprintsAndAdd() {
        guard let machine = pendingMachine else { return }
        let secret = pendingSecret
        isConnecting = true
        verifyTask = Task {
            do {
                try appState.trustDirectHosts(pendingIdentities)
                try Task.checkCancellation()
                try await appState.addDirectMachine(machine, password: secret)
                try Task.checkCancellation()
                dismiss()
            } catch is CancellationError {
                // 用户取消：不落盘。
            } catch {
                errorText = error.localizedDescription
                isConnecting = false
                resetPendingTrust()
            }
        }
    }

    private func cancelVerification() {
        verifyTask?.cancel()
        verifyTask = nil
        isConnecting = false
    }

    private func resetPendingTrust() {
        pendingIdentities = []
        pendingMachine = nil
        pendingSecret = nil
        fingerprintIsReplacement = false
        showFingerprintAlert = false
    }

    private func nonEmpty(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
