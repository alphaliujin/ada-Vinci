// SettingsView.swift
// 设置窗口内容（标准 Settings scene）：一般 / 机器 / 高级三个标签页 + 底部保存栏。
//
// 草稿语义（任务 15 约定）：
// - 设置窗口内的所有编辑先写入 SettingsDraft（@State 值类型），不触碰
//   Keychain 或 config.json；只有点「保存」才真正持久化；
// - 打开窗口时从 appState.config 载入非敏感配置；token 的「是否存在」与
//   环境变量的「值」从 Keychain 读取（token 值读入后立即丢弃，只保留布尔）；
// - 保存顺序：表单校验 → 写 Keychain（token / 环境变量值）→ 写 config.json
//   （只含环境变量键名）→ 用新配置重启监控；成功后显示「已保存」；
// - token 仅在 SecureField 被编辑且非空时写入；空输入绝不误删已有 token，
//   删除只能通过「清除」按钮（AppState.clearClientToken）；
// - 环境变量值只写入钥匙串，绝不进入 config.json、日志或界面明文字段。
//
// 全部颜色使用系统语义色/材质，不硬编码颜色；字体使用系统字体。

import AppKit
import SwiftUI
import AdaControllerCore

// MARK: - 草稿模型

/// 一条环境变量草稿（键 + 值）；id 用于 ForEach 的稳定标识。
struct EnvironmentEntry: Identifiable, Equatable {
    let id: UUID
    var key: String
    var value: String

    init(id: UUID = UUID(), key: String = "", value: String = "") {
        self.id = id
        self.key = key
        self.value = value
    }
}

/// 设置表单校验结果：各字段独立错误文案；全部为 nil 才允许保存。
struct SettingsValidation: Equatable {
    var relayError: String?
    var machinesError: String?
    var environmentError: String?
    var sessionLogError: String?

    /// 保存按钮的可用条件：所有字段均无错误。
    var isValid: Bool {
        relayError == nil && machinesError == nil && environmentError == nil
            && sessionLogError == nil
    }

    /// 保存栏使用的一句话摘要（第一条错误）。
    var summary: String? {
        relayError ?? machinesError ?? environmentError ?? sessionLogError
    }
}

/// 设置草稿：设置窗口内全部可编辑字段的完整副本（不直接持有 AppConfig，
/// 以便处理「空输入 → nil」「导入待保存 token」等中间状态）。
struct SettingsDraft: Equatable {
    var relayURL: String
    /// SecureField 中的新 token；只在 tokenEdited 为 true 且非空时写入钥匙串。
    var tokenDraft: String
    /// SecureField 是否被用户编辑过（决定保存时是否触碰 token）。
    var tokenEdited: Bool
    /// 钥匙串中是否已有 token（只记录存在性，绝不保存或展示 token 值）。
    var tokenPresent: Bool
    /// 从既有配置导入、尚未落盘的 token（只驻留内存，绝不回显）。
    var importedToken: String?
    var machines: [String]
    var claudeBinaryPath: String
    var model: String?
    var effort: String?
    /// 后台 Claude 会话使用的自定义 agent（config.agent，CLI --agent）。
    var agent: String?
    var permissionMode: PermissionMode
    var inheritUserSettings: Bool
    var workspacePath: String
    var sessionLogPath: String
    /// 默认智能体（新建会话初始选择）。
    var defaultAgent: AgentKind
    /// hermes-acp 可执行文件路径；空串表示自动发现。
    var hermesBinaryPath: String
    var environmentEntries: [EnvironmentEntry]
    var remoteToolsRequireApproval: Bool
    var customSystemPrompt: String
    /// 草稿载入时的配置基线；保存时用于判断字段是否被用户实际编辑。
    private var baseline: AppConfig

    /// 从已加载配置与钥匙串状态构造草稿。
    /// - Parameters:
    ///   - config: appState.config（环境变量只含键名）。
    ///   - tokenPresent: 钥匙串中是否已有 client token（仅存在性）。
    ///   - environmentValues: 由钥匙串 claude-environment JSON 解码出的值。
    init(config: AppConfig, tokenPresent: Bool,
         environmentValues: [String: String]) {
        self.relayURL = config.relayURL
        self.tokenDraft = ""
        self.tokenEdited = false
        self.tokenPresent = tokenPresent
        self.importedToken = nil
        self.machines = config.machines
        self.claudeBinaryPath = config.claudeBinaryPath ?? ""
        self.model = config.model
        self.effort = config.effort
        self.agent = config.agent
        self.permissionMode = config.permissionMode
        self.inheritUserSettings = config.inheritUserSettings
        self.workspacePath = config.workspacePath ?? ""
        self.sessionLogPath = config.sessionLogPath ?? ""
        self.defaultAgent = config.defaultAgent
        self.hermesBinaryPath = config.hermesBinaryPath ?? ""
        // 键来自配置（设计约定），值按同名键从钥匙串 JSON 中取。
        self.environmentEntries = config.environment.keys.sorted().map { key in
            EnvironmentEntry(key: key, value: environmentValues[key] ?? "")
        }
        self.remoteToolsRequireApproval = config.remoteToolsRequireApproval
        self.customSystemPrompt = config.customSystemPrompt ?? ""
        self.baseline = config
    }

    // MARK: 规范化值

    /// relayURL 去首尾空白后的值。
    var trimmedRelayURL: String {
        relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 机器名去空白后的清单（与 machines 一一对应，供校验与保存共用）。
    var trimmedMachines: [String] {
        machines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// 非空环境变量键及其值（键去空白）；全空行视为未填写、直接忽略。
    var environmentKeyValues: [(key: String, value: String)] {
        environmentEntries.compactMap { entry in
            let key = entry.key.trimmingCharacters(in: .whitespacesAndNewlines)
            return key.isEmpty ? nil : (key, entry.value)
        }
    }

    // MARK: 校验

    /// 表单校验：relay 必须是 ws/wss URL；机器名去空白后非空且唯一；
    /// 环境变量键名非空且唯一。工作目录允许留空（表示使用默认目录）。
    var validation: SettingsValidation {
        var result = SettingsValidation()

        // relay：ws/wss 且带主机名（与 ConfigStore 的宽松规则相比更严格）；
        // 明文 ws 只允许本机回环，远程 relay 必须 wss，避免 token 明文过网。
        if let url = URL(string: trimmedRelayURL),
           let scheme = url.scheme?.lowercased(),
           scheme == "ws" || scheme == "wss",
           let host = url.host, !host.isEmpty {
            if scheme == "ws", !ConfigStore.isLoopbackHost(host) {
                result.relayError = "远程中继必须使用 wss://；ws:// 仅允许本机回环地址"
                    + "（localhost、127.0.0.1、::1），以免 client token 明文传输"
            } else {
                result.relayError = nil
            }
        } else {
            result.relayError = "中继地址必须是 ws:// 或 wss:// 开头且包含主机名，"
                + "例如 wss://relay.example.com"
        }

        // machines：去空白后非空、不重复（空清单允许，只是没有可操作机器）。
        var seenMachines = Set<String>()
        for (index, name) in trimmedMachines.enumerated() {
            if name.isEmpty {
                result.machinesError = "第 \(index + 1) 行机器名为空：请填写名称或删除该行。"
                break
            }
            if !seenMachines.insert(name).inserted {
                result.machinesError = "机器名重复：「\(name)」，请删除重复项。"
                break
            }
        }

        // environment：键名非空、唯一；键空且值也空的行视为未填写。
        var seenKeys = Set<String>()
        for (index, entry) in environmentEntries.enumerated() {
            let key = entry.key.trimmingCharacters(in: .whitespacesAndNewlines)
            if key.isEmpty {
                if entry.value.isEmpty { continue }
                result.environmentError = "第 \(index + 1) 行环境变量缺少键名。"
                break
            }
            if !seenKeys.insert(key).inserted {
                result.environmentError = "环境变量键名重复：「\(key)」。"
                break
            }
        }

        // 会话日志保存路径：留空不启用；非空必须为绝对路径或以 ~ 开头且无控制字符。
        let logPath = sessionLogPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !logPath.isEmpty {
            if logPath.rangeOfCharacter(from: .controlCharacters) != nil {
                result.sessionLogError = "会话日志保存路径不能包含控制字符。"
            } else if !(logPath.hasPrefix("/") || logPath.hasPrefix("~")) {
                result.sessionLogError = "会话日志保存路径必须是绝对路径（/ 开头）或以 ~ 开头，"
                    + "例如 ~/Documents/ADA-logs；留空则不启用。"
            }
        }
        return result
    }

    // MARK: 保存载荷

    /// 保存时应写入钥匙串的 token：
    /// - SecureField 被编辑且非空 → 新 token；
    /// - 否则若存在导入的 token → 导入值（保存后生效）；
    /// - 否则 nil（不触碰已有 token，空输入绝不删除）。
    var tokenToSave: String? {
        let typed = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if tokenEdited, !typed.isEmpty { return typed }
        if let importedToken, !importedToken.isEmpty { return importedToken }
        return nil
    }

    /// 保存时应写入钥匙串的环境变量值（键去空白；值原样写入）。
    var environmentValuesToSave: [String: String] {
        var values: [String: String] = [:]
        for pair in environmentKeyValues {
            values[pair.key] = pair.value
        }
        return values
    }

    /// 构造待保存的 AppConfig：以保存瞬间的配置为底，只覆盖用户在草稿中
    /// 实际修改过的字段。这样设置窗口打开期间从侧栏导入/删除的 relay 或机器
    /// 不会被旧草稿回滚，直连机器等非草稿字段也原样保留。
    func makeConfig(preserving current: AppConfig) -> AppConfig {
        var environment: [String: String] = [:]
        for pair in environmentKeyValues {
            environment[pair.key] = ""
        }
        let customPrompt = customSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        var config = current

        let relayURLValue = trimmedRelayURL
        if relayURLValue != baseline.relayURL.trimmingCharacters(in: .whitespacesAndNewlines) {
            config.relayURL = relayURLValue
        }

        let machineValues = trimmedMachines.filter { !$0.isEmpty }
        if machineValues != baseline.machines {
            config.machines = machineValues
        }

        let binaryValue = Self.nonEmpty(claudeBinaryPath)
        if binaryValue != baseline.claudeBinaryPath {
            config.claudeBinaryPath = binaryValue
        }
        if model != baseline.model { config.model = model }
        if effort != baseline.effort { config.effort = effort }
        if defaultAgent != baseline.defaultAgent { config.defaultAgent = defaultAgent }
        let hermesBinaryValue = Self.nonEmpty(hermesBinaryPath)
        if hermesBinaryValue != baseline.hermesBinaryPath {
            config.hermesBinaryPath = hermesBinaryValue
        }
        let agentValue = Self.nonEmpty(agent)
        if agentValue != baseline.agent { config.agent = agentValue }

        if environment != baseline.environment {
            config.environment = environment
        }
        let baselinePrompt = (baseline.customSystemPrompt ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if customPrompt != baselinePrompt {
            config.customSystemPrompt = customPrompt.isEmpty ? nil : customSystemPrompt
        }
        if inheritUserSettings != baseline.inheritUserSettings {
            config.inheritUserSettings = inheritUserSettings
        }
        let workspaceValue = Self.nonEmpty(workspacePath)
        if workspaceValue != baseline.workspacePath {
            config.workspacePath = workspaceValue
        }
        let sessionLogValue = Self.nonEmpty(sessionLogPath)
        if sessionLogValue != baseline.sessionLogPath {
            config.sessionLogPath = sessionLogValue
        }

        // “远程工具逐次确认”既影响启动权限模式，也写入配置以保持一致。
        if remoteToolsRequireApproval != baseline.remoteToolsRequireApproval {
            config.remoteToolsRequireApproval = remoteToolsRequireApproval
        }
        config.permissionMode = config.remoteToolsRequireApproval ? .ask : .bypass
        return config
    }

    /// 保存成功后规范化草稿：清空 token 输入、去掉各类空白、丢弃全空行。
    /// - Parameters:
    ///   - tokenSaved: 本次是否真的写入了 token（决定 tokenPresent）。
    ///   - savedConfig: 实际落盘的配置，作为下一次合并的基线。
    mutating func commitAfterSave(tokenSaved: Bool, savedConfig: AppConfig) {
        baseline = savedConfig
        var values: [String: String] = [:]
        for pair in environmentKeyValues {
            values[pair.key] = pair.value
        }
        relayURL = savedConfig.relayURL
        machines = savedConfig.machines
        claudeBinaryPath = savedConfig.claudeBinaryPath ?? ""
        model = savedConfig.model
        effort = savedConfig.effort
        agent = savedConfig.agent
        defaultAgent = savedConfig.defaultAgent
        hermesBinaryPath = savedConfig.hermesBinaryPath ?? ""
        permissionMode = savedConfig.permissionMode
        inheritUserSettings = savedConfig.inheritUserSettings
        workspacePath = savedConfig.workspacePath ?? ""
        sessionLogPath = savedConfig.sessionLogPath ?? ""
        environmentEntries = savedConfig.environment.keys.sorted().map { key in
            EnvironmentEntry(key: key, value: values[key] ?? "")
        }
        remoteToolsRequireApproval = savedConfig.remoteToolsRequireApproval
        customSystemPrompt = savedConfig.customSystemPrompt ?? ""
        tokenDraft = ""
        tokenEdited = false
        importedToken = nil
        if tokenSaved { tokenPresent = true }
    }

    /// 去首尾空白；nil 或空白返回 nil（供建配置时省略空字段）。
    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - 设置窗口

/// 设置窗口根视图：三个标签页共享同一份草稿，底部固定保存栏。
public struct SettingsView: View {
    @EnvironmentObject private var appState: AppState

    /// 全部可编辑字段的草稿副本；初始值在窗口出现时由 loadIfNeeded() 覆盖。
    @State private var draft: SettingsDraft
    @State private var didLoad = false
    /// 载入期错误（读取钥匙串失败等），常驻底部提示。
    @State private var loadError: String?
    /// 最近一次保存的失败原因（内联展示，不弹阻塞 alert）。
    @State private var saveError: String?
    /// 是否显示「已保存」；任何后续编辑都会让它失效。
    @State private var saveConfirmation = false
    /// 最近一次保存后的草稿快照：commitAfterSave 会规范化草稿并触发
    /// onChange，只有与快照不同的后续编辑才应清除「已保存」提示。
    @State private var savedDraftSnapshot: SettingsDraft?

    public init() {
        _draft = State(initialValue: SettingsDraft(config: AppConfig(),
                                                   tokenPresent: false,
                                                   environmentValues: [:]))
    }

    public var body: some View {
        VStack(spacing: 0) {
            TabView {
                GeneralSettingsTab(draft: $draft)
                    .tabItem { Label("一般", systemImage: "gearshape") }
                MachinesSettingsTab(draft: $draft)
                    .tabItem { Label("机器", systemImage: "desktopcomputer") }
                AgentSettingsTab(draft: $draft)
                    .tabItem { Label("智能体", systemImage: "brain") }
                AdvancedSettingsTab(draft: $draft)
                    .tabItem { Label("高级", systemImage: "slider.horizontal.3") }
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 8)

            Divider()
            footer
        }
        .frame(minWidth: 620, minHeight: 460)
        .onAppear { loadIfNeeded() }
        .onChange(of: draft) { _, newValue in
            // 保存成功后的规范化会更新草稿（含私有基线），不应清掉提示；
            // 只有用户再次编辑（与保存时快照不同）才让它失效。
            if saveConfirmation, newValue != savedDraftSnapshot {
                saveConfirmation = false
            }
        }
    }

    // MARK: - 底部保存栏

    /// 保存按钮被禁用时的提示文案；可保存时返回 nil（按钮显示常规说明）。
    private var saveDisabledReason: String? {
        if loadError != nil {
            return "读取钥匙串失败，暂时无法安全保存；请解决上方错误后重新打开设置。"
        }
        if let summary = draft.validation.summary {
            return "请先修正表单中的错误：\(summary)"
        }
        return nil
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let loadError {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(loadError)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            } else if let saveError {
                Image(systemName: "exclamationmark.octagon.fill")
                    .foregroundStyle(.red)
                Text(saveError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            } else if saveConfirmation {
                Label("已保存", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
                    .accessibilityIdentifier("settings-saved-label")
            } else if let summary = draft.validation.summary {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            Button("保存") {
                save()
            }
            .keyboardShortcut("s", modifiers: .command)
            .buttonStyle(.borderedProminent)
            // 载入钥匙串失败时禁止保存：此时草稿里的环境变量值不可信，
            // 保存会用空值覆盖钥匙串中的真实值（宁可先解决钥匙串错误）。
            .disabled(!draft.validation.isValid || loadError != nil)
            .help(saveDisabledReason ?? "保存全部设置（⌘S）")
            .accessibilityIdentifier("settings-save-button")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    // MARK: - 载入

    /// 首次出现时载入配置与钥匙串状态（幂等）。
    /// token 只读取存在性（值读入后立即丢弃）；环境变量值从 Keychain JSON 解码。
    private func loadIfNeeded() {
        guard !didLoad else { return }
        didLoad = true

        let snapshot = appState.secretSnapshot()
        draft = SettingsDraft(config: appState.config,
                              tokenPresent: snapshot.tokenPresent,
                              environmentValues: snapshot.environmentValues)
        loadError = snapshot.error
        saveConfirmation = false
    }

    // MARK: - 保存

    /// 校验草稿并交给 AppState 持久化；成功显示「已保存」，失败内联展示原因。
    private func save() {
        let validation = draft.validation
        guard validation.isValid else {
            saveError = validation.summary ?? "表单中存在错误，请先修正。"
            saveConfirmation = false
            return
        }
        saveError = nil
        let token = draft.tokenToSave
        let config = draft.makeConfig(preserving: appState.config)
        let error = appState.save(config: config,
                                  token: token,
                                  environmentValues: draft.environmentValuesToSave)
        if let error {
            saveError = error
            saveConfirmation = false
        } else {
            draft.commitAfterSave(tokenSaved: token != nil, savedConfig: config)
            savedDraftSnapshot = draft
            saveConfirmation = true
        }
    }
}
