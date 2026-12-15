// GeneralSettingsTab.swift
// 设置「一般」页：relay 地址与 token（钥匙串）、测试连接、Claude CLI 路径与
// 登录状态、模型 / effort / 权限模式、配置继承与工作目录。
//
// 交互约定（任务 15）：
// - 全部字段编辑草稿副本（由 SettingsView 统一保存），本页不直接持久化；
// - token 使用 SecureField，占位文案只提示「已保存在钥匙串」，绝不回显值；
//   「清除」按钮显式删除钥匙串中的 token（AppState.clearClientToken）；
// - 「测试连接」「检查登录状态」都针对已保存的配置运行，界面明确提示需先保存；
// - 自动检测：ClaudeBinaryLocator 定位可执行文件并把路径填回草稿，随后探测版本；
// - 权限模式附说明文字；关闭「继承用户配置」时给出隔离模式警示。

import AppKit
import SwiftUI
import AdaControllerCore

/// 设置「一般」页。
struct GeneralSettingsTab: View {
    @Binding var draft: SettingsDraft
    @EnvironmentObject private var appState: AppState

    /// 可选模型（与输入区模型菜单一致，CLI 常见别名）。
    private static let modelOptions = ["sonnet", "opus", "haiku", "fable"]
    /// effort 取值（与 ConfigStore.validate 允许的集合一致）。
    private static let effortOptions = ["low", "medium", "high", "xhigh", "max"]

    @State private var testingConnection = false
    @State private var connectionResult: String?
    @State private var detectingBinary = false
    @State private var versionText: String?
    @State private var checkingLogin = false
    @State private var loginResult: String?
    @State private var didAutoDetect = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                relayGroup
                claudeGroup
                modelAndPermissionGroup
                workspaceGroup
                sessionLogGroup
            }
            .padding(.vertical, 4)
        }
        .onAppear { autoDetectIfNeeded() }
    }

    // MARK: - relay

    private var relayGroup: some View {
        GroupBox("中继服务器") {
            VStack(alignment: .leading, spacing: 10) {
                TextField("中继地址（ws:// 或 wss://）", text: $draft.relayURL)
                    .accessibilityIdentifier("settings-relay-field")
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                if let error = draft.validation.relayError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                HStack(spacing: 8) {
                    SecureField("客户端令牌", text: $draft.tokenDraft,
                                prompt: Text(draft.tokenPresent
                                             ? "已保存在钥匙串（输入新值可替换）"
                                             : "未设置：粘贴中转服务器生成的 app token"))
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: draft.tokenDraft) { _, newValue in
                            // 只记录「用户输入过」；空输入不会删除已有 token。
                            if !newValue.isEmpty { draft.tokenEdited = true }
                        }
                    Button("清除") {
                        clearToken()
                    }
                    .disabled(!draft.tokenPresent && draft.tokenDraft.isEmpty)
                    .help("从钥匙串删除已保存的客户端令牌")
                }

                Text(tokenHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    Button("测试连接") {
                        testConnection()
                    }
                    .disabled(testingConnection)
                    if testingConnection {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text("使用已保存的中继地址与令牌；修改后需先保存。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if let connectionResult {
                    Text(connectionResult)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(connectionResult.hasPrefix("连接成功") ? .green : .orange)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(6)
        }
    }

    /// token 行的说明文字：区分「已在钥匙串」与「已导入待保存」两种状态。
    private var tokenHint: String {
        var text = "令牌只保存在系统钥匙串，绝不写入配置文件、日志或界面明文。"
            + "app token 在中转服务器管理面生成（auth.mode: app_token）；"
            + "static 模式仍使用 server 配置里的 client_token。"
        if draft.importedToken != nil {
            text += "已从导入结果获得令牌，点「保存」后写入钥匙串。"
        }
        return text
    }

    // MARK: - Claude CLI

    private var claudeGroup: some View {
        GroupBox("Claude CLI") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    TextField("可执行文件路径（留空自动发现）", text: $draft.claudeBinaryPath)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                    Button("自动检测") {
                        detectBinary()
                    }
                    .disabled(detectingBinary)
                    if detectingBinary {
                        ProgressView()
                            .controlSize(.small)
                    }
                }

                HStack(spacing: 10) {
                    Text(versionLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("检查登录状态") {
                        checkLogin()
                    }
                    .disabled(checkingLogin)
                    if checkingLogin {
                        ProgressView()
                            .controlSize(.small)
                    }
                }

                if let loginResult {
                    ScrollView {
                        Text(loginResult)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 120)
                    .padding(8)
                    .background(Color(nsColor: .textBackgroundColor),
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }

                Text("登录检查运行 `claude auth status`（5 秒超时），针对已保存的路径与配置。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(6)
        }
    }

    private var versionLabel: String {
        if let versionText {
            return "版本：\(versionText)"
        }
        return draft.claudeBinaryPath.isEmpty
            ? "版本：尚未检测" : "版本：未知（可点击「自动检测」）"
    }

    // MARK: - 模型与权限

    /// 模型选项：基础别名 + 配置中已有的自定义模型名（保证下拉框能显示当前值，
    /// 不会因列表缺项而在界面上变成空白）。
    private var modelOptions: [String] {
        var options = Self.modelOptions
        if let model = draft.model, !model.isEmpty, !options.contains(model) {
            options.insert(model, at: 0)
        }
        return options
    }

    private var modelAndPermissionGroup: some View {
        GroupBox("模型与权限") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 14) {
                    Text("模型")
                        .foregroundStyle(.secondary)
                    Picker("", selection: $draft.model) {
                        Text("默认").tag(String?.none)
                        ForEach(modelOptions, id: \.self) { option in
                            Text(option).tag(String?.some(option))
                        }
                    }
                    .labelsHidden()
                    .frame(width: 120)

                    Text("思考强度")
                        .foregroundStyle(.secondary)
                    Picker("", selection: $draft.effort) {
                        Text("默认").tag(String?.none)
                        ForEach(Self.effortOptions, id: \.self) { option in
                            Text(option).tag(String?.some(option))
                        }
                    }
                    .labelsHidden()
                    .frame(width: 120)
                    Spacer()
                }

                HStack(spacing: 14) {
                    Text("权限模式")
                        .foregroundStyle(.secondary)
                    Text("bypassPermissions（固定）")
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(.orange)
                    Spacer()
                }
                Text("控制端调用 Claude CLI 一律使用 bypassPermissions：本机工具全部"
                     + "自动放行、不再弹出确认；直连机器的工具调用仍会在 App 内逐次确认。"
                     + "请仅在受控环境中使用。")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)

                Divider()

                Toggle("继承用户 Claude 配置（~/.claude）", isOn: $draft.inheritUserSettings)
                if !draft.inheritUserSettings {
                    Label("隔离模式：不加载用户级插件、hooks 与权限 allow 规则；"
                          + "认证需由环境变量或 CLI 登录提供，本机既有规则不再生效。",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    Text("继承模式下，用户 settings 中已 allow 的规则与 hooks 会直接生效，"
                         + "不经过应用的权限确认。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(6)
        }
    }

    // MARK: - 工作目录

    private var workspaceGroup: some View {
        GroupBox("工作目录") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    TextField("留空使用默认目录", text: $draft.workspacePath)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                    Button("选择…") {
                        chooseWorkspace()
                    }
                }
                Text("默认：\(AppPaths.workspaceURL.path)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .padding(6)
        }
    }

    // MARK: - 会话日志

    private var sessionLogGroup: some View {
        GroupBox("会话日志") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    TextField("留空不启用；选择保存目录", text: $draft.sessionLogPath)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                        .accessibilityIdentifier("settings-session-log-path-field")
                    Button("选择…") {
                        chooseSessionLogDirectory()
                    }
                }
                if let error = draft.validation.sessionLogError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                Text("每新建会话按创建时间在该目录下建子目录，写入 log.md 与会话内容分片"
                     + " session-*.md；当前分片超过 400 KB 且空闲 1 分钟后自动新建分片。"
                     + "留空不启用。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(6)
        }
    }

    // MARK: - 动作

    /// 测试连接（针对已保存的配置；结果内联展示，不弹 alert）。
    private func testConnection() {
        testingConnection = true
        connectionResult = nil
        Task {
            connectionResult = await appState.testConnection()
            testingConnection = false
        }
    }

    /// 自动检测 claude 可执行文件：优先尊重草稿中的显式路径，
    /// 找不到时按默认链（PATH → 常见位置 → 登录 shell）搜索，随后探测版本。
    private func detectBinary() {
        detectingBinary = true
        let explicitPath = draft.claudeBinaryPath
        Task {
            let locator = ClaudeBinaryLocator()
            if let url = await locator.locate(explicitPath: explicitPath) {
                draft.claudeBinaryPath = url.path
                versionText = await locator.version(at: url) ?? "未知"
            } else {
                versionText = nil
                loginResult = "未找到 claude 可执行文件：请确认已安装 Claude Code，"
                    + "或在路径栏手动填写绝对路径。"
            }
            detectingBinary = false
        }
    }

    /// 首次进入页面自动检测一次（不阻塞界面，异步执行）。
    private func autoDetectIfNeeded() {
        guard !didAutoDetect else { return }
        didAutoDetect = true
        detectBinary()
    }

    /// 检查登录状态（运行 `claude auth status`，5 秒超时）。
    private func checkLogin() {
        checkingLogin = true
        loginResult = nil
        Task {
            loginResult = await appState.loginStatus()
            checkingLogin = false
        }
    }

    /// 清除钥匙串中的 token：显式删除，并重新确认存在性（失败时如实反映）。
    private func clearToken() {
        appState.clearClientToken()
        draft.tokenDraft = ""
        draft.tokenEdited = false
        draft.importedToken = nil
        do {
            draft.tokenPresent = try KeychainSecretStore()
                .get(account: SecretAccounts.clientToken) != nil
        } catch {
            draft.tokenPresent = false
            connectionResult = "读取钥匙串失败：\(error.localizedDescription)"
        }
    }

    /// 选择工作目录（NSOpenPanel，只允许目录、单选）。
    private func chooseWorkspace() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "选择"
        panel.message = "选择 claude 会话的工作目录"
        if panel.runModal() == .OK, let url = panel.url {
            draft.workspacePath = url.path
        }
    }

    /// 选择会话日志保存目录（留空即停用；选择后启用）。
    private func chooseSessionLogDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "选择"
        panel.message = "选择会话日志保存目录"
        if panel.runModal() == .OK, let url = panel.url {
            draft.sessionLogPath = url.path
        }
    }
}
