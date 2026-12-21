// AppState.swift
// 应用级视图模型：装配全部核心服务，维护配置/监控/会话/权限/日志的对外状态，
// 并把用户动作翻译成服务调用（设计文档 §6.1「视图层不直接触碰进程/网络」）。
//
// 职责：
// - 启动装配：确保数据目录、加载配置（config.json）、读取 Keychain token、
//   载入历史会话列表、订阅权限请求流、启动 relay 监控；
// - 会话操作：新建 / 打开 / 发送 / 停止 / 落盘用户轮次；
// - 监控操作：刷新机器、测试连接、重建 relay 监控（重新连接）；
// - 配置操作：保存配置并按新配置重启监控（绝不把密钥写入日志）；
// - 兼容导入：从 AdaLocal config.json 或 ada-vinci 凭据文件导入 relay 地址、
//   机器清单与 client token（ConfigImporter，只读原文件）。
//
// 并发语义：@MainActor（全部发布状态只在主线程读写）；actor 服务（LogStore、
// RelayMonitorService、PermissionCoordinator）的调用一律通过 Task/await 桥接，
// 不阻塞主线程。启动失败只发布 fatalError 文案，绝不崩溃（设计文档 §7.2）。

import AppKit
import Foundation
import SwiftUI
import AdaControllerCore

/// 设置页展示用的导入摘要；不含原始 token。
public struct ImportedMachineTokenSummary: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let label: String

    public init(id: UUID, label: String) {
        self.id = id
        self.label = label
    }
}

/// 应用级状态与动作入口。
@MainActor
public final class AppState: ObservableObject {

    // MARK: - 对视图发布的状态

    /// 当前生效的非敏感配置（启动时从 config.json 加载，保存时整体替换）。
    @Published public private(set) var config: AppConfig
    /// 最近一次监控快照；监控未启动时为 nil。
    @Published public private(set) var snapshot: MonitorSnapshot?
    /// 直连机器的最近一次状态（独立于 relay 监控）。
    @Published public private(set) var directStatuses: [MachineStatus] = []
    /// 历史会话列表（按 updatedAt 降序）。
    @Published public private(set) var sessions: [ChatSession] = []
    /// 当前打开的会话；nil 表示尚未开始任何会话。
    @Published public private(set) var activeSession: ChatSession?
    /// 待用户确认的权限请求（sheet 数据源）；由 PermissionCoordinator 的
    /// updates() 流驱动。声明为可写以支持 `.sheet(item:)` 的展示生命周期绑定。
    @Published public var permissionRequest: PermissionRequest?
    /// 待用户确认删除的会话；侧栏右键与聊天页工具栏都写入它，
    /// 主窗口据此呈现唯一的确认 alert（避免两处视图各挂一份）。
    @Published public var sessionPendingDeletion: ChatSession?
    /// 新建会话的主机选择 sheet 是否可见（已配置机器时由 requestNewChat 置位）。
    @Published public var isNewChatPickerPresented = false
    /// 新建会话后一次性填入输入框的示例文本；ChatView 消费后置空。
    @Published public var pendingComposerPrefill: String?
    /// 启动级错误（缺 token、配置损坏等）：主窗口顶部常驻横幅，不阻塞浏览。
    @Published public private(set) var fatalError: String?
    /// 内存中的结构化日志（LogsSheet 展示）。
    @Published public private(set) var logs: [LogEntry] = []
    /// 已导入的被控端 token 摘要（只含标签，不含 token）。
    @Published public private(set) var machineTokens: [ImportedMachineTokenSummary] = []
    /// 导入列表读取/校验失败的可操作错误；nil 表示正常。
    @Published public private(set) var machineTokenError: String?

    /// relay（含自动发现）与直连机器的合并状态：直连机器优先于同名 relay 行。
    /// 尚无快照时按配置清单展示「未知」。
    public var machines: [MachineStatus] {
        let relay = snapshot?.machines ?? config.machines.map {
            MachineStatus(name: $0, state: .unknown, channels: 0)
        }
        let direct = config.directMachines.map { machine in
            directStatuses.first(where: { $0.name == machine.name })
                ?? MachineStatus(name: machine.name, state: .unknown, channels: 0)
        }
        let merged = MachineMerge.merging(relay: relay, direct: direct)
        return merged.map { status in
            guard let alias = MachineAliases.normalized(config.machineAliases[status.name]) else {
                return status
            }
            var updated = status
            updated.displayName = alias
            return updated
        }
    }

    /// 该机器是否已有别名。
    public func alias(forMachine name: String) -> String? {
        MachineAliases.normalized(config.machineAliases[name])
    }

    /// 会话绑定主机列表的展示文本：优先机器别名/展示名，未知机器回落原名。
    public func bindingDisplayText(_ names: [String]) -> String {
        names.map { displayLabel(for: $0) }.joined(separator: "、")
    }

    /// 单台机器的展示名：当前机器列表（含 relay 别名/身份）优先，其次本地别名，最后原名。
    private func displayLabel(for name: String) -> String {
        machines.first { $0.name == name }?.label
            ?? MachineAliases.normalized(config.machineAliases[name])
            ?? name
    }

    /// 设置或清除机器别名：本地校验并落盘后，中继机器立即同步到 relay。
    /// - Returns: 成功返回 nil；失败返回可读错误文案。
    public func setMachineAlias(_ alias: String?, forMachine name: String) -> String? {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !MachineAliases.containsForbiddenCharacter(key) else {
            return "机器标识无效，无法设置别名"
        }
        let normalized: String?
        if let alias {
            if let error = MachineAliases.validationError(alias) {
                return error
            }
            normalized = MachineAliases.normalized(alias)
        } else {
            normalized = nil
        }
        var updated = config
        if let normalized {
            updated.machineAliases[key] = normalized
        } else {
            updated.machineAliases.removeValue(forKey: key)
        }
        do {
            try ConfigStore.validate(updated)
            try configStore.save(updated)
        } catch {
            log(.error, "机器", "保存机器别名失败：\(error.localizedDescription)")
            return "保存别名失败：\(error.localizedDescription)"
        }
        config = updated
        if let normalized {
            log(.info, "机器", "设置别名：\(key) → \(normalized)")
        } else {
            log(.info, "机器", "恢复机器原名：\(key)")
        }
        if !isDirectMachine(key) {
            syncAliasToRelay(key: key, alias: normalized)
        }
        return nil
    }

    /// 该机器名是否来自直连配置。
    public func isDirectMachine(_ name: String) -> Bool {
        config.directMachines.contains { $0.name == name }
    }

    /// 该机器名是否为自动发现（且不属于手工配置/直连）的在线机器。
    public func isDiscoveredMachine(_ name: String) -> Bool {
        guard let names = snapshot?.discoveredNames, names.contains(name) else { return false }
        return !config.machines.contains(name) && !isDirectMachine(name)
    }

    /// 会话控制器（视图直接观察它的 messages/streaming/state 等状态）。
    public let chatController: ChatController

    // MARK: - 依赖

    private let configStore: ConfigStore
    private let secretStore: any SecretStoring
    private let aliasClient: RelayAliasClient
    private let aliasRetryDelays: [Duration]
    private let transcriptStore: TranscriptStore
    private let logStore: LogStore
    private let coordinator: PermissionCoordinator
    /// UI 测试/预览注入的验证器；nil 时使用真实系统 SSH。
    private let directVerifierOverride: (any DirectSSHVerifying & DirectMachineChecking & DirectHostTrusting)?

    // MARK: - 内部状态

    /// relay 监控服务；配置变化（URL/token/机器清单）时整体重建。
    private var monitor: RelayMonitorService?
    /// 消费监控快照的任务。
    private var monitorTask: Task<Void, Never>?
    /// 直连机器监控（完全独立于 relay）。
    private var directMonitor: DirectMonitorService?
    private var directMonitorTask: Task<Void, Never>?
    /// 每台机器最新的别名同步任务及其代次；同一机器再次改别名会取消旧任务，
    /// 避免过期别名在重试成功后覆盖最新值。
    private var aliasSyncTasks: [String: Task<Void, Never>] = [:]
    private var aliasSyncGenerations: [String: UUID] = [:]
    /// 消费权限请求流的任务。
    private var permissionTask: Task<Void, Never>?
    /// Keychain 中的 relay client token；nil 表示尚未配置。
    private var clientToken: String?
    /// 钥匙串中的被控端 token 记录（原始值只在内存与 Keychain 中）。
    private var machineTokenRecords: [ImportedMachineToken] = []
    /// start() 幂等守卫（窗口重建时可能被重复调用）。
    private var hasStarted = false
    /// shutdown() 幂等守卫（applicationShouldTerminate 可能被重复触发）。
    private var hasShutDown = false
    /// 记录「上次快照的 relay 状态」，用于只在状态切换时写日志。
    private var lastRelayState: RelayState?
    /// 记录「上次发现错误」，用于只在变化时写日志（避免每轮刷屏）。
    private var lastDiscoveryError: String?
    /// 记录「上次发现数量」，用于只在数量变化时写日志。
    private var lastDiscoveredCount: Int?
    /// 正在删除中的会话 id：阻止删除等待期间再次打开/发送到该会话。
    private var deletingSessionIDs: Set<UUID> = []

    /// 缺少 token 时的固定提示；导入/保存后据此清除同一条横幅。
    private static let missingTokenMessage =
        "尚未配置中继客户端令牌：请打开设置填写，或使用侧栏「导入」读取既有配置。"

    // MARK: - 初始化

    /// 创建应用状态；全部依赖可注入（默认指向真实路径/钥匙串）。
    public init(configStore: ConfigStore = ConfigStore(url: AppPaths.configURL),
                secretStore: (any SecretStoring)? = nil,
                transcriptStore: TranscriptStore = TranscriptStore(
                    directory: AppPaths.sessionsDirectory),
                logStore: LogStore = LogStore(
                    capacity: 2000,
                    fileURL: AppPaths.supportDirectory.appendingPathComponent("logs.ndjson")),
                coordinator: PermissionCoordinator = PermissionCoordinator(),
                directVerifier: (any DirectSSHVerifying & DirectMachineChecking & DirectHostTrusting)? = nil,
                aliasClient: RelayAliasClient = RelayAliasClient(),
                aliasRetryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(5),
                                                .seconds(10), .seconds(30)]) {
        self.configStore = configStore
        self.aliasClient = aliasClient
        self.aliasRetryDelays = aliasRetryDelays.isEmpty ? [.seconds(1)] : aliasRetryDelays
        let uitest: Bool
        #if DEBUG
        uitest = ProcessInfo.processInfo.environment["ADA_CONTROLLER_UITEST"] == "1"
        #else
        uitest = false
        #endif
        self.secretStore = secretStore ?? (uitest ? InMemorySecretStore() : KeychainSecretStore())
        self.transcriptStore = transcriptStore
        self.logStore = logStore
        self.coordinator = coordinator
        self.directVerifierOverride = directVerifier ?? Self.uitestVerifier(enabled: uitest)
        self.config = AppConfig()
        let chat = ChatController(coordinator: coordinator,
                                  transcriptStore: transcriptStore,
                                  logStore: logStore,
                                  secretStore: self.secretStore)
        self.chatController = chat
        // 会话落盘后刷新侧栏（弱引用避免 AppState → ChatController → 闭包 → AppState 环）。
        chat.onSessionUpdate = { [weak self] session in
            self?.upsertSession(session)
        }
    }

    // MARK: - 启动

    /// 启动装配（幂等）：目录 → 配置 → token → 会话列表 → 权限流 → 监控。
    /// 任一环节失败都转为 fatalError 提示并继续，保证窗口始终可用。
    public func start() {
        guard !hasStarted else { return }
        hasStarted = true

        do {
            try AppPaths.ensureDirectories()
        } catch {
            fatalError = "无法创建应用数据目录：\(error.localizedDescription)"
            log(.error, "应用", fatalError ?? "无法创建应用数据目录")
        }

        loadConfiguration()
        loadClientToken()
        loadMachineTokens()
        sessions = transcriptStore.list()
        startPermissionUpdates()
        reloadLogs()

        if machineTokenError == nil, let token = clientToken, !token.isEmpty {
            startMonitor(token: token)
        }
        startDirectMonitor()
        if clientToken?.isEmpty != false {
            if config.machines.isEmpty, !config.directMachines.isEmpty {
                log(.info, "应用", "未配置 relay token：仅使用直连机器")
            } else {
                fatalError = Self.missingTokenMessage
                log(.warn, "应用", Self.missingTokenMessage)
            }
        }
        log(.info, "应用", "ADA-controller 已启动")
    }

    /// 从 config.json 加载配置；文件缺失时回落默认值，其它错误展示横幅。
    private func loadConfiguration() {
        do {
            config = try configStore.loadOrDefault()
        } catch {
            config = AppConfig()
            fatalError = "加载配置失败：\(error.localizedDescription)"
            log(.error, "配置", fatalError ?? "加载配置失败")
        }
    }

    /// 从钥匙串读取 relay client token（值绝不写日志）。
    private func loadClientToken() {
        do {
            clientToken = try secretStore.get(account: SecretAccounts.clientToken)
        } catch {
            clientToken = nil
            fatalError = "读取中继令牌失败：\(error.localizedDescription)"
            log(.error, "钥匙串", fatalError ?? "读取中继令牌失败")
        }
    }

    /// 从钥匙串读取被控端 token 导入列表；损坏/超限时展示错误并跳过监控。
    /// 超限列表仍读入内存用于逐项移除，避免只能靠覆盖写入丢光全部旧 token。
    private func loadMachineTokens() {
        do {
            machineTokenRecords = try MachineTokenStore.load(from: secretStore)
            machineTokenError = nil
        } catch MachineTokenStoreError.limit {
            do {
                machineTokenRecords = try MachineTokenStore.loadForRepair(from: secretStore)
                machineTokenError = "读取被控端 token 失败："
                    + MachineTokenStoreError.limit.localizedDescription
                log(.error, "钥匙串", machineTokenError ?? "读取被控端 token 失败")
            } catch {
                applyMachineTokenLoadFailure(error)
            }
        } catch {
            applyMachineTokenLoadFailure(error)
        }
        syncMachineTokenSummaries()
    }

    private func applyMachineTokenLoadFailure(_ error: Error) {
        machineTokenRecords = []
        machineTokenError = "读取被控端 token 失败：\(error.localizedDescription)"
        log(.error, "钥匙串", machineTokenError ?? "读取被控端 token 失败")
    }

    private func syncMachineTokenSummaries() {
        machineTokens = machineTokenRecords.map {
            ImportedMachineTokenSummary(id: $0.id, label: $0.label)
        }
    }

    /// 导入一个被控端 token；成功返回 nil，失败返回可展示文案（不回显 token）。
    public func importMachineToken(_ raw: String, label: String) -> String? {
        do {
            let updated = try MachineTokenStore.importToken(
                raw, label: label, into: machineTokenRecords)
            try MachineTokenStore.save(updated, to: secretStore)
            machineTokenRecords = updated
            machineTokenError = nil
            syncMachineTokenSummaries()
            restartMonitorAfterMachineTokenChange()
            log(.info, "机器", "已导入被控端 token（共 \(updated.count) 个）")
            return nil
        } catch {
            return "导入失败：\(error.localizedDescription)"
        }
    }

    /// 移除一个被控端 token；成功返回 nil，失败返回可展示文案。
    public func removeMachineToken(id: UUID) -> String? {
        let updated = MachineTokenStore.remove(id: id, from: machineTokenRecords)
        guard updated.count != machineTokenRecords.count else { return nil }
        do {
            try MachineTokenStore.save(updated, to: secretStore)
            machineTokenRecords = updated
            if updated.count > MachineTokenStore.maxTokens {
                machineTokenError = "读取被控端 token 失败："
                    + MachineTokenStoreError.limit.localizedDescription
                syncMachineTokenSummaries()
                log(.info, "机器",
                    "已移除被控端 token（剩余 \(updated.count) 个，仍超过上限）")
                return nil
            }
            machineTokenError = nil
            syncMachineTokenSummaries()
            restartMonitorAfterMachineTokenChange()
            log(.info, "机器", "已移除被控端 token（剩余 \(updated.count) 个）")
            return nil
        } catch {
            return "移除失败：\(error.localizedDescription)"
        }
    }

    private func restartMonitorAfterMachineTokenChange() {
        guard let token = clientToken, !token.isEmpty else { return }
        startMonitor(token: token)
    }

    private var machineTokenHashes: [String] {
        MachineTokenStore.hashes(machineTokenRecords)
    }

    // MARK: - 会话操作

    /// 发起新建会话：总是先让用户选择智能体（以及可选的绑定主机）。
    /// - Parameter prefill: 新建后一次性填入输入框的文本（空态示例使用）。
    public func requestNewChat(prefill: String? = nil) {
        // 先置位选择框，再发布 prefill，确保 ChatView 不会在弹窗期间消费草稿。
        isNewChatPickerPresented = true
        pendingComposerPrefill = prefill
    }

    /// 取消新建会话选择，并丢弃待填入的示例文本。
    public func cancelNewChat() {
        isNewChatPickerPresented = false
        pendingComposerPrefill = nil
    }

    /// 创建并立即启动一个会话；boundMachines 为空表示本机会话。
    ///
    /// 绑定列表只来自选择界面（配置中的机器）；这里仍做规范化与去重，
    /// 防止调用方传入空白项。绑定写入转录，之后的恢复沿用同一列表。
    public func createNewChat(boundMachines: [String],
                              directBindings: [String: UUID] = [:],
                              agent: AgentKind = .claude) {
        isNewChatPickerPresented = false
        let bound = MachineNames.normalized(boundMachines)
        let now = Date()
        let session = ChatSession(title: "新会话",
                                  createdAt: now,
                                  updatedAt: now,
                                  messages: [],
                                  boundMachines: bound,
                                  directBindings: directBindings,
                                  agentKind: agent)
        do {
            try transcriptStore.save(session)
        } catch {
            log(.error, "会话", "新建会话落盘失败：\(error.localizedDescription)")
        }
        upsertSession(session)
        activeSession = session
        beginChat(session)
        let binding = bound.isEmpty ? "本机会话" : "绑定 " + bound.joined(separator: "、")
        log(.info, "会话",
            "新建会话 \(session.id.uuidString.lowercased())（\(binding) · \(agent.displayName)）")
    }

    /// 打开历史会话：以 --resume 语义启动新进程（设计文档 §6.9）。
    ///
    /// 点击拦截范围收窄为「同一会话且进程仍在运行或正在启动」：仅此时忽略点击，
    /// 避免误杀进行中的轮次；其余状态（idle / stopped / failed）一律重新 begin，
    /// 作为失败后的直接重试入口（例如缺 token/CLI 启动失败、补齐后在侧栏点回原会话）。
    /// 会话消息随传入的 session 原样带回归约器，resumeID 路径保持不变。
    public func open(_ session: ChatSession) {
        guard !deletingSessionIDs.contains(session.id) else { return }
        let isSameSession = chatController.sessionID == session.id
        let isActiveOrStarting = chatController.state == .running
            || chatController.state == .starting
        if isSameSession && isActiveOrStarting {
            return
        }
        // 重试同一会话时优先使用内存中更新过的 activeSession 副本，保留最新消息。
        let target = activeSession?.id == session.id ? (activeSession ?? session) : session
        activeSession = target
        beginChat(target)
        log(.info, "会话", "打开会话：\(target.title)")
    }

    /// 让 ChatController 启动指定会话（内部会先收尾旧会话）。
    private func beginChat(_ session: ChatSession) {
        let config = self.config
        let token = clientToken ?? ""
        var aliases: [String: String] = [:]
        for name in MachineNames.normalized(session.boundMachines) {
            let label = displayLabel(for: name)
            if label != name {
                aliases[name] = label
            }
        }
        Task { [chatController] in
            await chatController.begin(session: session, config: config, token: token,
                                      machineAliases: aliases)
        }
    }

    /// 发送用户消息。
    ///
    /// 写入顺序（设计约定）：先把用户轮次追加到当前会话并落盘，再交给进程发送。
    /// 进程未运行（或正在切换会话）时不发送：追加一条 system 错误行、保留输入文本
    /// （返回 false 让输入区不清空），绝不崩溃。
    /// - Returns: 是否已交给 Claude 进程发送。
    @discardableResult
    public func send(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var session = activeSession else { return false }
        // 删除等待期间不再接受新消息：进程马上会被停止，文件也会被删除。
        guard !deletingSessionIDs.contains(session.id) else { return false }

        // 目标校验：会话正在切换时，控制器里的进程属于旧会话，不能发送。
        // 上一轮任务未结束时同样拒绝，避免把消息排进 CLI 的任务队列。
        guard chatController.sessionID == session.id,
              chatController.state == .running,
              !chatController.isTurnActive else {
            let reason: String
            if chatController.sessionID != session.id {
                reason = "会话正在切换"
            } else if chatController.state != .running {
                reason = "\(chatController.agentDisplayName) 进程未运行（\(chatController.state.displayText)）"
            } else {
                reason = "上一轮任务尚未结束"
            }
            appendSystemRow("消息未发送：\(reason)。请稍候重试或新建对话。", to: &session)
            log(.warn, "会话", "发送失败：\(reason)")
            return false
        }

        let now = Date()
        let message = ChatMessage(kind: .user(text: text), timestamp: now)
        session.messages.append(message)
        session.updatedAt = now
        // 首条用户消息生成会话标题（去除换行、截断 40 字符，设计文档 §6.9）。
        if session.title == "新会话" {
            let title = Self.sessionTitle(from: trimmed)
            session.title = title
            chatController.updateSessionTitle(title)
        }
        activeSession = session
        chatController.acceptUserMessage(message)
        persist(session)
        chatController.send(text)
        return true
    }

    /// 在当前会话里追加一条 system 提示行（错误/说明），并同步内存流与磁盘。
    private func appendSystemRow(_ text: String, to session: inout ChatSession) {
        let message = ChatMessage(kind: .system(text: text), timestamp: Date())
        session.messages.append(message)
        session.updatedAt = message.timestamp
        activeSession = session
        chatController.acceptUserMessage(message)
        persist(session)
    }

    /// 保存指定会话并同步侧栏列表（用户轮次 / 系统提示行的即时落盘）。
    /// ChatController 内部也会在其事件推进时落盘；两者写入的是同一份会话 id，
    /// 后写者覆盖前者，内容都来自各自的最新状态，不会互相破坏。
    private func persist(_ session: ChatSession) {
        do {
            try transcriptStore.save(session)
            upsertSession(session)
        } catch {
            log(.error, "会话", "保存会话失败：\(error.localizedDescription)")
        }
    }

    /// 停止当前轮次（interrupt，不结束会话）。
    public func stopTurn() {
        chatController.interrupt()
    }

    /// 删除会话（不可恢复）：停止其进程 → 删除转录文件 → 清理会话级 MCP 配置 →
    /// 从侧栏移除。调用方必须先经用户确认（sessionPendingDeletion + 主窗口 alert）。
    ///
    /// 顺序很重要：shutdown() 会先把当前会话落盘再停止进程；若先删文件，
    /// 这一步会把文件写回来。因此先做进程收尾与落盘压制，再删文件。
    /// 删除失败时保留列表与当前会话（进程已停止，可重试或重新打开）。
    public func deleteSession(_ session: ChatSession) async {
        let id = session.id
        guard !deletingSessionIDs.contains(id) else { return }
        deletingSessionIDs.insert(id)
        defer { deletingSessionIDs.remove(id) }

        // 压制该会话的迟到落盘；仅当控制器当前目标就是它时才作废进行中的启动。
        chatController.prepareForDeletion(of: id)
        if chatController.requestedSessionID == id {
            await chatController.shutdown()
            await coordinator.cancelAll()
        }

        do {
            try transcriptStore.delete(id: id)
        } catch {
            chatController.cancelPreparedDeletion(of: id)
            fatalError = "删除会话失败：\(error.localizedDescription)"
            log(.error, "会话", fatalError ?? "删除会话失败")
            return
        }
        removeSessionSupportFiles(id)

        // 等待期间用户可能已新建/切换到别的会话：只清理仍指向被删会话的界面状态。
        if chatController.requestedSessionID == id {
            chatController.reset()
        }
        if activeSession?.id == id {
            activeSession = nil
        }
        sessions.removeAll { $0.id == id }
        log(.info, "会话", "已删除会话：\(session.title)")
    }

    /// 清理会话级 MCP/helper 配置目录（内含 client token 副本）；失败只记日志。
    private func removeSessionSupportFiles(_ id: UUID) {
        let directory = AppPaths.mcpDirectory
            .appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            log(.warn, "会话", "清理会话配置目录失败：\(directory.path)：\(error.localizedDescription)")
        }
    }

    /// 退出应用。
    /// 走 NSApplication.terminate：AppDelegate.applicationShouldTerminate 会先
    /// 执行 shutdown()（有活动工作时），再允许进程退出。
    public func quit() {
        NSApplication.shared.terminate(nil)
    }

    // MARK: - 退出收尾

    /// 是否有需要收尾的活动工作：会话进程正在启动/运行，或 relay 监控在运行。
    /// AppDelegate 据此决定退出是立即完成（.terminateNow）还是先异步收尾。
    public var hasActiveWork: Bool {
        switch chatController.state {
        case .starting, .running:
            return true
        case .idle, .stopped, .failed:
            break
        }
        return monitor != nil || directMonitor != nil || chatController.sessionLog.isActive
    }

    /// 退出前收尾（幂等、有界）：停止 claude 子进程与 relay 监控。
    ///
    /// 由 AppDelegate 在 `.terminateLater` 期间调用并等待完成后再回复系统。
    /// 会话进程的 stop 内部为有界轮询（关 stdin → SIGTERM → SIGKILL，最长约
    /// 7 秒）；监控停止是取消消费任务 + 异步关闭连接，不阻塞退出。
    /// 重复调用（多次 ⌘Q）直接返回，绝不重复收尾。
    public func shutdown() async {
        guard !hasShutDown else { return }
        hasShutDown = true
        // 先撤掉权限流订阅，避免退出过程中再弹出权限 sheet。
        permissionTask?.cancel()
        permissionTask = nil
        // 停止 claude 子进程：否则「退出」后它（连同 ada-mcp 与第二条 relay
        // 连接）仍会跑完当前轮次，长时间远端工具调用可能持续数分钟。
        await chatController.shutdown(invalidateStartup: true)
        chatController.sessionLog.shutdown()
        stopMonitor()
        stopDirectMonitor()
        for task in aliasSyncTasks.values { task.cancel() }
        aliasSyncTasks.removeAll()
        aliasSyncGenerations.removeAll()
        log(.info, "应用", "退出收尾完成：会话进程与 relay 监控已停止")
    }

    // MARK: - 权限

    /// 订阅权限协调器的 UI 流：活动请求变化即刷新 sheet 数据源。
    private func startPermissionUpdates() {
        permissionTask?.cancel()
        let coordinator = self.coordinator
        permissionTask = Task { [weak self] in
            let stream = await coordinator.updates()
            for await request in stream {
                guard let self else { return }
                self.permissionRequest = request
            }
        }
    }

    /// 用户在权限 sheet 中的选择：交给协调器回执 CLI（以当前请求 id 为准）。
    public func resolvePermission(_ choice: PermissionPromptChoice) {
        guard let request = permissionRequest else { return }
        log(.info, "权限", "用户选择 \(choice.rawValue)（工具：\(request.toolName)）")
        let coordinator = self.coordinator
        Task {
            let resolved = await coordinator.resolve(requestID: request.id, choice: choice)
            if !resolved {
                log(.warn, "权限", "请求已失效（可能已超时或被 CLI 撤回）")
            }
        }
    }

    // MARK: - 直连机器

    /// 验证并登记一台直连机器。成功后更新内存配置与监控；失败不留下配置或密码。
    /// 首次主机指纹确认在 Task 4 的登录表单中接入；未接入前按 fail closed 拒绝。
    public func addDirectMachine(_ machine: DirectMachine, password: String?) async throws {
        let registrar = DirectMachineRegistrar(configStore: configStore,
                                               secretStore: secretStore,
                                               verifier: makeDirectChecker())
        let updated = try await registrar.add(machine, password: password, current: config)
        config = updated
        startDirectMonitor()
        log(.info, "直连", "已添加直连机器 \(machine.name)（\(machine.host)）")
    }

    /// 返回未知主机的待确认指纹；已信任时为空数组。
    /// replacingStored=true 时强制重扫（用于主机密钥变化后的显式更新）。
    public func pendingDirectHostIdentities(
        for machine: DirectMachine,
        replacingStored: Bool = false
    ) async throws -> [HostIdentity] {
        try await makeDirectChecker().pendingHostIdentities(machine,
                                                            replacingStored: replacingStored)
    }

    /// 用户确认指纹后写入应用自有 known_hosts。
    public func trustDirectHosts(_ identities: [HostIdentity]) throws {
        try makeDirectChecker().trustHosts(identities)
    }

    /// 删除直连机器：使监控丢弃该 ID → 保存配置 → 删除 Keychain 密码。
    /// 配置保存失败时不报告成功，并恢复监控；密码清理失败单独报告。
    public func removeDirectMachine(id: UUID) async throws {
        guard let machine = config.directMachines.first(where: { $0.id == id }) else { return }
        await directMonitor?.invalidate(id: id)

        var updated = config
        updated.directMachines.removeAll { $0.id == id }
        do {
            try configStore.save(updated)
        } catch {
            startDirectMonitor()
            throw error
        }
        config = updated
        chatController.invalidateDirectMachine(id: id)
        do {
            try makeDirectChecker().forgetHosts(machine)
        } catch {
            log(.warn, "直连", "清理 \(machine.name) 的主机密钥记录失败：\(error.localizedDescription)")
        }
        do {
            try secretStore.set(nil,
                                account: SecretAccounts.directSSHPassword(id: id))
        } catch {
            log(.error, "直连", "删除 \(machine.name) 的 SSH 密码失败：\(error.localizedDescription)")
            startDirectMonitor()
            throw DirectRegistrationError.cleanupFailed(
                "机器已从列表删除，但清理钥匙串密码失败：\(error.localizedDescription)")
        }
        startDirectMonitor()
        log(.info, "直连", "已删除直连机器 \(machine.name)")
    }

    /// 创建用于登录/后台检查的 SSH 验证器（askpass 来自 App 包内 helper）。
    private func makeDirectChecker() -> any DirectSSHVerifying & DirectMachineChecking & DirectHostTrusting {
        if let directVerifierOverride { return directVerifierOverride }
        let askpass = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/ada-ssh-askpass", isDirectory: false)
        return DirectLoginService(
            executor: ProcessSSHExecutor(),
            askpassURL: FileManager.default.isExecutableFile(atPath: askpass.path) ? askpass : nil,
            hostKeyConfirmer: { _ in false })
    }

    /// DEBUG 构建下按环境变量启用假验证器；Release 恒为 nil。
    private static func uitestVerifier(
        enabled: Bool
    ) -> (any DirectSSHVerifying & DirectMachineChecking & DirectHostTrusting)? {
        #if DEBUG
        guard enabled else { return nil }
        let raw = ProcessInfo.processInfo.environment["ADA_CONTROLLER_UITEST_SSH"] ?? "success"
        return UITestDirectVerifier(mode: UITestDirectVerifier.Mode(rawValue: raw) ?? .success)
        #else
        return nil
        #endif
    }

    /// 设置页读取钥匙串状态（存在性与环境变量值），失败时返回错误文案。
    public func secretSnapshot() -> (tokenPresent: Bool,
                                     environmentValues: [String: String],
                                     error: String?) {
        var errors: [String] = []
        var tokenPresent = false
        var environmentValues: [String: String] = [:]
        do {
            tokenPresent = try secretStore.get(account: SecretAccounts.clientToken) != nil
        } catch {
            errors.append("读取钥匙串 token 失败：\(error.localizedDescription)")
        }
        do {
            if let json = try secretStore.get(account: SecretAccounts.claudeEnvironment) {
                environmentValues = try EnvironmentSecrets.decode(json)
            }
        } catch {
            errors.append("读取钥匙串环境变量失败：\(error.localizedDescription)")
        }
        return (tokenPresent, environmentValues,
                errors.isEmpty ? nil : errors.joined(separator: "\n"))
    }

    /// 按当前配置重建直连监控；密码只从 Keychain 读取到内存。
    private func startDirectMonitor() {
        stopDirectMonitor()
        let entries: [DirectMonitorService.Entry] = config.directMachines.map { machine in
            var password: String?
            if machine.usesPassword {
                password = try? secretStore.get(
                    account: SecretAccounts.directSSHPassword(id: machine.id))
            }
            return DirectMonitorService.Entry(machine: machine, password: password)
        }
        guard !entries.isEmpty else {
            directStatuses = []
            return
        }
        let service = DirectMonitorService(
            configuration: .init(entries: entries),
            checker: makeDirectChecker())
        directMonitor = service
        directMonitorTask = Task { [weak self] in
            let snapshots = service.snapshots()
            let startTask = Task { await service.start() }
            for await statuses in snapshots {
                guard let self else { break }
                self.directStatuses = statuses
            }
            startTask.cancel()
            await service.stop()
        }
        log(.info, "直连", "开始检查 \(entries.count) 台直连机器")
    }

    private func stopDirectMonitor() {
        directMonitorTask?.cancel()
        directMonitorTask = nil
        if let directMonitor {
            Task { await directMonitor.stop() }
            self.directMonitor = nil
        }
    }

    // MARK: - 监控与配置

    /// 保存设置的完整入口（设置草稿 → 钥匙串 → config.json → 重启监控）。
    ///
    /// 顺序与语义（任务 15 约定）：
    /// 1. 先按 ConfigStore 的规则校验配置；失败直接返回可读文案，不落盘；
    /// 2. token 仅当调用方显式提供（SecureField 被编辑）且非空时写入钥匙串；
    ///    nil / 空串表示「不触碰已有 token」——空输入绝不会误删密钥，
    ///    删除只能走 clearClientToken()（设置页「清除」按钮）；
    /// 3. 环境变量的「值」整体编码为 JSON 写入钥匙串（claude-environment）；
    /// 4. 配置落盘：environment 只保留键名（值置空串），值绝不进入 config.json；
    /// 5. 用（可能更新的）token 重启监控，成功后清除过期的启动横幅。
    ///
    /// - Parameters:
    ///   - config: 待保存配置；`environment` 的键即需要注入的环境变量。
    ///   - token: 用户在 SecureField 中新输入的 token；nil 表示未编辑。
    ///   - environmentValues: 环境变量键到值的映射（只写入钥匙串）。
    /// - Returns: 成功返回 nil；失败返回面向用户的错误文案（可直接内联展示）。
    public func save(config newConfig: AppConfig, token: String?,
                     environmentValues: [String: String]) -> String? {
        // 1. 配置校验（relayURL / machines / effort / workspacePath）。
        do {
            try ConfigStore.validate(newConfig)
        } catch {
            log(.error, "配置", "保存被拒绝：\(error.localizedDescription)")
            return error.localizedDescription
        }
        // 防御性兜底：环境变量键名非空且唯一（设置页已校验，这里再查一次，
        // 避免其它调用方绕过 UI 直接保存出坏配置）。
        var seenKeys = Set<String>()
        for rawKey in newConfig.environment.keys {
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else {
                return "环境变量键名不能为空。"
            }
            guard seenKeys.insert(key).inserted else {
                return "环境变量键名重复：「\(key)」。"
            }
        }

        // 2. token：只在显式提供且非空时写入；空串视为「未提供」。
        if let token = token?.trimmingCharacters(in: .whitespacesAndNewlines),
           !token.isEmpty {
            do {
                try secretStore.set(token, account: SecretAccounts.clientToken)
                clientToken = token
            } catch {
                log(.error, "钥匙串", "写入中继令牌失败：\(error.localizedDescription)")
                return "写入中继令牌失败：\(error.localizedDescription)"
            }
        }

        // 3. 环境变量值：整体 JSON 写入钥匙串；空字典写成 {}，不会残留旧值。
        do {
            let json = try EnvironmentSecrets.encode(environmentValues)
            try secretStore.set(json, account: SecretAccounts.claudeEnvironment)
        } catch {
            log(.error, "钥匙串", "写入环境变量失败：\(error.localizedDescription)")
            return "写入环境变量失败：\(error.localizedDescription)"
        }

        // 4. 配置落盘：environment 只保留键名，值一律置空串（设计文档 §6.8）。
        var persisted = newConfig
        persisted.environment = newConfig.environment.reduce(into: [:]) { result, pair in
            let key = pair.key.trimmingCharacters(in: .whitespacesAndNewlines)
            result[key] = ""
        }
        do {
            try configStore.save(persisted)
        } catch {
            log(.error, "配置", "保存配置失败：\(error.localizedDescription)")
            return "保存配置失败：\(error.localizedDescription)"
        }
        config = persisted

        // 5. 用（可能更新的）token 重启监控；日志只含地址、机器名与键名。
        let hasToken = !(clientToken?.isEmpty ?? true)
        if let token = clientToken, !token.isEmpty {
            startMonitor(token: token)
        } else {
            stopMonitor()
        }
        startDirectMonitor()
        clearStaleBanners(hasToken: hasToken)
        if !hasToken, config.machines.isEmpty, !config.directMachines.isEmpty,
           fatalError == Self.missingTokenMessage {
            fatalError = nil
        }
        log(.info, "配置",
            "已保存配置（relay：\(persisted.relayURL)，机器："
            + (persisted.machines.isEmpty ? "无" : persisted.machines.joined(separator: ", "))
            + "，环境变量键："
            + (persisted.environment.isEmpty
                ? "无" : persisted.environment.keys.sorted().joined(separator: ", "))
            + "）")
        return nil
    }

    /// 清除钥匙串中的 relay client token（设置页「清除」按钮，显式删除）。
    /// 删除后停止监控并恢复「缺少 token」的横幅提示；失败只记日志（不崩溃）。
    public func clearClientToken() {
        do {
            try secretStore.set(nil, account: SecretAccounts.clientToken)
            clientToken = nil
            stopMonitor()
            if fatalError == nil || fatalError == Self.missingTokenMessage {
                fatalError = Self.missingTokenMessage
            }
            log(.info, "钥匙串", "已清除中继客户端令牌")
        } catch {
            log(.error, "钥匙串",
                "清除中继客户端令牌失败：\(error.localizedDescription)")
        }
    }

    /// 保存成功后清除与「缺 token / 保存失败 / 读取 token 失败」相关的过期横幅。
    /// 其它启动期错误（如无法创建数据目录）保持原样；无 token 时保留缺 token 提示。
    private func clearStaleBanners(hasToken: Bool) {
        guard let message = fatalError else { return }
        if message.hasPrefix("保存配置失败") || message.hasPrefix("读取中继令牌失败") {
            fatalError = nil
        } else if hasToken, message == Self.missingTokenMessage {
            fatalError = nil
        }
    }

    /// 设置「下一会话生效」的 effort（不重建监控，也不影响当前进程）。
    public func setEffortForNextSession(_ effort: String?) {
        var updated = config
        updated.effort = effort
        do {
            try configStore.save(updated)
            config = updated
            log(.info, "配置", "下一会话 effort：\(effort ?? "默认")")
        } catch {
            log(.error, "配置", "保存 effort 失败：\(error.localizedDescription)")
        }
    }

    /// 重连一台被控机器：直连机器清除暂停标记并立即探活；中继机器触发整体刷新。
    public func reconnectMachine(named name: String) {
        if let machine = config.directMachines.first(where: { $0.name == name }) {
            log(.info, "直连", "手动重连 \(name)")
            Task { await directMonitor?.refreshNow(id: machine.id) }
        } else {
            log(.info, "机器", "手动刷新 \(name) 的在线状态")
            refreshMachines()
        }
    }

    /// 从列表删除一台被控机器（直连或中继）；成功返回 nil，失败返回可展示的错误。
    public func removeMachine(named name: String) async -> String? {
        if let direct = config.directMachines.first(where: { $0.name == name }) {
            do {
                try await removeDirectMachine(id: direct.id)
                return nil
            } catch {
                return "删除直连机器失败：\(error.localizedDescription)"
            }
        }
        guard config.machines.contains(name) else {
            return "机器「\(name)」不在配置中。"
        }
        var updated = config
        updated.machines.removeAll { $0 == name }
        do {
            try configStore.save(updated)
        } catch {
            return "保存配置失败：\(error.localizedDescription)"
        }
        config = updated
        // 先滤掉旧快照里的同名单，避免删除后列表短暂残留。
        if var current = snapshot {
            current.machines.removeAll { $0.name == name }
            snapshot = current
        }
        if let token = clientToken, !token.isEmpty {
            startMonitor(token: token)
        } else {
            stopMonitor()
        }
        log(.info, "机器", "已从列表删除 \(name)")
        return nil
    }

    /// 刷新全部被控机器的在线状态。
    public func refreshMachines() {
        guard monitor != nil || directMonitor != nil else {
            log(.warn, "机器", "没有可刷新的机器")
            return
        }
        log(.info, "机器", "手动刷新机器状态")
        Task {
            await monitor?.refreshNow()
            await directMonitor?.refreshNow()
        }
    }

    /// 重新连接 relay：停止并重建监控服务（RelayMonitorService 的流不可复用）。
    public func reconnectRelay() {
        guard let token = clientToken, !token.isEmpty else {
            fatalError = Self.missingTokenMessage
            return
        }
        startMonitor(token: token)
        log(.info, "relay", "正在重新连接 relay…")
    }

    // MARK: - 设置检测（测试连接 / 登录状态 / 钥匙串自检）

    /// 用一份临时监控服务测试当前（已保存）配置的 relay 连通性。
    ///
    /// 约定（任务 15）：
    /// - 使用临时 RelayMonitorService，借助 .bufferingNewest(1) 快照流观察状态；
    /// - 不携带机器清单：单台机器的探活最长 5 秒，会挤占 8 秒预算，而本测试只回答
    ///   「relay 是否可用、token 是否被接受」；机器状态请用「机器」页刷新；
    /// - 最多等待 8 秒：relay 进入 .connected（成功）或 .failed（认证/版本被拒绝，
    ///   该状态为终态、不会重试）即返回；其余状态（连接中/重连中）在超时后按
    ///   「未完成」报告；
    /// - 无论成败都停止并释放临时服务；结果文案绝不包含 token。
    public func testConnection() async -> String {
        guard let token = clientToken, !token.isEmpty else {
            return "尚未配置中继客户端令牌：请先在「一般」页填写并保存。"
        }
        guard let url = URL(string: config.relayURL),
              let scheme = url.scheme?.lowercased(), scheme == "ws" || scheme == "wss",
              let host = url.host, !host.isEmpty else {
            return "中继地址无效：\(config.relayURL)。请填写 ws:// 或 wss:// 开头的地址。"
        }

        let service = RelayMonitorService(
            configuration: RelayMonitorService.Configuration(relayURL: url,
                                                            token: token,
                                                            machines: []),
            refreshInterval: .seconds(1))
        let stream = service.snapshots()
        let startedAt = ContinuousClock.now
        await service.start()

        // 消费者在 relay 进入终态时立即返回；否则由 8 秒看门狗取消，
        // AsyncStream 的迭代在任务取消时结束，并返回最近一次快照。
        let consumer = Task.detached { () -> MonitorSnapshot? in
            var latest: MonitorSnapshot?
            for await snapshot in stream {
                latest = snapshot
                switch snapshot.relay.state {
                case .connected, .failed:
                    return snapshot
                case .connecting, .reconnecting, .stopped:
                    continue
                }
            }
            return latest
        }
        let watchdog = Task.detached {
            try? await Task.sleep(for: .seconds(8))
            consumer.cancel()
        }
        let snapshot = await consumer.value
        watchdog.cancel()
        await service.stop()

        let elapsed = startedAt.duration(to: ContinuousClock.now)
        let seconds = String(format: "%.1f",
                             Double(elapsed.components.seconds)
                             + Double(elapsed.components.attoseconds) / 1e18)

        guard let snapshot else {
            log(.warn, "relay", "测试连接失败：未获得任何状态快照")
            return "测试连接失败：未从中继获得任何状态快照。"
        }
        let status = snapshot.relay
        switch status.state {
        case .connected:
            log(.info, "relay", "测试连接成功（耗时 \(seconds) 秒）")
            return "连接成功：中继已连接（耗时 \(seconds) 秒）。"
        case .failed:
            let reason = status.lastError ?? "未知原因"
            log(.warn, "relay", "测试连接失败：\(reason)")
            return "连接失败：\(SecretMasker.mask(reason))。请检查中继地址与客户端令牌。"
        case .connecting, .reconnecting:
            let detail = status.lastError.map { "（\(SecretMasker.mask($0))）" } ?? ""
            log(.warn, "relay",
                "测试连接未完成：\(status.state.rawValue)\(detail)")
            return "连接未完成（等待 8 秒）：当前状态「\(status.state.displayName)」"
                + "\(detail)。请检查网络、中继地址与令牌。"
        case .stopped:
            log(.warn, "relay", "测试连接已停止")
            return "测试连接已停止。"
        }
    }

    /// 检查 claude 登录状态：定位可执行文件后运行 `claude auth status`（5 秒超时），
    /// 返回可读的退出码 / stdout / stderr 文本（经全局掩码，绝不包含 token）。
    ///
    /// 实现说明：ProcessRunner 在非零退出时只抛出 stderr，而 `claude auth status`
    /// 在未登录时会以退出码 1 + stdout JSON 报告状态，stdout 不能丢。因此通过
    /// 登录 shell（与 ClaudeBinaryLocator 的探测方式一致）执行命令，并用固定格式的
    /// 标记行回传真实退出码。可执行文件路径按 POSIX 单引号规则转义
    /// （' → '\''），命令其余部分为固定文本，不存在拼接注入。
    public func loginStatus() async -> String {
        let locator = ClaudeBinaryLocator()
        guard let binary = await locator.locate(explicitPath: config.claudeBinaryPath) else {
            return "未找到 claude 可执行文件：请在「一般」页填写路径或点击「自动检测」，保存后重试。"
        }
        let quotedPath = "'" + binary.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let command = "\(quotedPath) auth status; printf '\\n__ADA_AUTH_EXIT__%d\\n' \"$?\""
        do {
            let result = try await ProcessRunner().run(
                executable: URL(fileURLWithPath: "/bin/zsh"),
                arguments: ["-lc", command],
                timeout: 5)
            let (stdout, exitCode) = Self.splitAuthOutput(result.stdout)
            let stderr = String(decoding: result.stderr, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let exitText = exitCode.map(String.init) ?? "未知"
            log(.info, "claude", "登录状态检查完成：退出码 \(exitText)")
            var lines = ["可执行文件：\(binary.path)", "退出码：\(exitText)"]
            lines.append("stdout：")
            lines.append(stdout.isEmpty ? "（空）" : SecretMasker.mask(stdout))
            lines.append("stderr：")
            lines.append(stderr.isEmpty ? "（空）" : SecretMasker.mask(stderr))
            return lines.joined(separator: "\n")
        } catch ProcessRunnerError.timedOut {
            log(.warn, "claude", "登录状态检查超时（5 秒）")
            return "登录状态检查超时（5 秒）：\(binary.path) auth status 未返回。"
        } catch {
            log(.error, "claude", "登录状态检查失败：\(error.localizedDescription)")
            return "无法运行 claude auth status：\(error.localizedDescription)"
        }
    }

    /// 拆分「命令输出 + 退出码标记行」：返回去掉标记后的输出去尾空白与解析出的退出码。
    /// 标记行由 loginStatus 的 shell 命令以 `__ADA_AUTH_EXIT__<code>` 固定格式输出。
    private static func splitAuthOutput(_ data: Data) -> (stdout: String, exitCode: Int32?) {
        let text = String(decoding: data, as: UTF8.self)
        guard let marker = text.range(of: "__ADA_AUTH_EXIT__", options: .backwards) else {
            return (text.trimmingCharacters(in: .whitespacesAndNewlines), nil)
        }
        let exitText = text[marker.upperBound...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let stdout = String(text[..<marker.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (stdout, Int32(exitText))
    }

    /// 钥匙串冒烟自检：用专用测试账户（与真实 token / 环境变量隔离）依次写入、
    /// 读回并删除一个随机值，覆盖 Task 3 遗留的真实钥匙串冒烟验证。
    /// 任何一步失败都尽力清理测试条目，并返回可读原因（不崩溃）。
    public func verifyKeychain() async -> String {
        let account = "com.ada-vinci.ADA-controller.keychain-smoke"
        let store = KeychainSecretStore()
        let probeValue = "smoke-\(UUID().uuidString)"
        do {
            try store.set(probeValue, account: account)
            let readBack = try store.get(account: account)
            try store.set(nil, account: account)
            guard readBack == probeValue else {
                log(.error, "钥匙串", "钥匙串自检失败：读回的值与写入不一致")
                return "钥匙串自检失败：读回的值与写入的值不一致。"
            }
            log(.info, "钥匙串", "钥匙串自检通过（写入、读取、删除）")
            return "钥匙串自检通过：写入、读取、删除均正常。"
        } catch {
            // 尽力删除测试条目，避免残留；失败不覆盖主错误。
            try? store.set(nil, account: account)
            log(.error, "钥匙串", "钥匙串自检失败：\(error.localizedDescription)")
            return "钥匙串自检失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 日志与数据目录

    /// 导出当前日志快照为 UTF-8 纯文本，并把文件权限收紧为 0600。
    ///
    /// 数据源为最近一次刷新后的内存快照（`logs`，与设置页日志查看器一致），
    /// 行格式与 LogStore.exportData() 相同（时间 + 级别 + 来源 + 文本，均已掩码）。
    /// 日志查看器的「刷新」按钮可先拉取最新内容再导出。
    public func exportLogs(to url: URL) throws {
        let data = Self.exportText(from: logs)
        do {
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                 ofItemAtPath: url.path)
        } catch {
            throw LogExportError.io(
                "导出日志失败：\(url.path)：\(error.localizedDescription)")
        }
    }

    /// 在访达中打开应用数据目录（support 根目录，懒创建）。
    public func openDataDirectory() {
        do {
            try AppPaths.ensureDirectories()
        } catch {
            log(.warn, "应用", "打开数据目录前创建目录失败：\(error.localizedDescription)")
        }
        let url = AppPaths.supportDirectory
        if NSWorkspace.shared.open(url) {
            log(.info, "应用", "打开数据目录：\(url.path)")
        } else {
            log(.warn, "应用", "无法打开数据目录：\(url.path)")
        }
    }

    /// 把日志条目渲染为与 LogStore.exportData() 相同格式的纯文本。
    private static func exportText(from entries: [LogEntry]) -> Data {
        guard !entries.isEmpty else { return Data() }
        let formatter = ISO8601DateFormatter()
        let lines = entries.map { entry in
            "\(formatter.string(from: entry.timestamp)) [\(entry.level.rawValue)] "
            + "\(entry.source): \(entry.text)"
        }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    /// 订阅日志快照（LogsSheet 打开/刷新时调用）。
    public func reloadLogs() {
        Task {
            logs = await logStore.snapshot()
        }
    }

    // MARK: - 兼容导入

    /// 从 AdaLocal 的 config.json 导入 relay 地址、机器清单、client token
    /// 与被控端 token（后者迁移到 Keychain，失败则整体回滚）。
    /// - Returns: 面向用户的结果文案（成功或失败原因，均不含 token 值）。
    @discardableResult
    public func importFromAdaLocal(url: URL = ConfigImporter.defaultAdaLocalURL) -> String {
        do {
            let imported = try ConfigImporter.fromAdaLocal(url: url)
            return apply(imported: imported, source: "AdaLocal 配置")
        } catch {
            return "导入失败：\(error.localizedDescription)"
        }
    }

    /// 从 ada-vinci 的 relay-credentials.txt 导入 client token。
    /// - Returns: 面向用户的结果文案（成功或失败原因，均不含 token 值）。
    @discardableResult
    public func importCredentials() -> String {
        do {
            let imported = try ConfigImporter.fromCredentials()
            return apply(imported: imported, source: "ada-vinci 凭据文件")
        } catch {
            return "导入失败：\(error.localizedDescription)"
        }
    }

    /// 把导入结果应用到配置与钥匙串，并按需重建监控。
    private func apply(imported: ImportedConfig, source: String) -> String {
        var updated = config
        let previous = config
        let previousClientToken = clientToken
        let previousMachineTokens = machineTokenRecords
        var appliedParts: [String] = []
        var importedToken: String?
        if let relayURL = imported.relayURL, !relayURL.isEmpty {
            updated.relayURL = relayURL
            appliedParts.append("中继地址")
        }
        if !imported.machines.isEmpty {
            updated.machines = imported.machines
            appliedParts.append("机器清单")
        }
        if let token = imported.clientToken, !token.isEmpty {
            importedToken = token
            appliedParts.append("客户端令牌")
        }
        if !imported.machineTokens.isEmpty {
            appliedParts.append("被控端令牌")
        }
        guard !appliedParts.isEmpty else {
            return "没有从\(source)中找到可导入的字段（relayURL / machines / clientToken）。"
        }
        // 先落盘配置，再写钥匙串：配置保存失败时不能留下已被替换的 token。
        do {
            try configStore.save(updated)
            config = updated
        } catch {
            return "导入失败：配置校验未通过：\(error.localizedDescription)"
        }
        if let token = importedToken {
            do {
                try secretStore.set(token, account: SecretAccounts.clientToken)
                clientToken = token
            } catch {
                log(.error, "导入", "写入客户端令牌失败：\(error.localizedDescription)")
                // 配置已落盘但 token 未更新：回滚配置，避免半导入状态。
                rollbackConfig(to: previous)
                return "导入失败：写入客户端令牌失败：\(error.localizedDescription)"
            }
        }
        // 被控端 token 只迁移有效项；重复项跳过，非法项忽略，容量等错误整体回滚。
        let migratedCount: Int
        do {
            migratedCount = try migrateMachineTokens(imported.machineTokens)
        } catch {
            log(.error, "导入", "迁移被控端 token 失败：\(error.localizedDescription)")
            rollbackConfig(to: previous)
            rollbackClientToken(to: previousClientToken)
            machineTokenRecords = previousMachineTokens
            syncMachineTokenSummaries()
            return "导入失败：迁移被控端 token 失败：\(error.localizedDescription)"
        }
        if let token = clientToken, !token.isEmpty {
            startMonitor(token: token)
            if fatalError == Self.missingTokenMessage {
                fatalError = nil
            }
        }
        log(.info, "导入",
            "已从\(source)导入：\(appliedParts.joined(separator: "、"))"
            + "（被控端 token 迁移 \(migratedCount) 个，不回显 token）")
        return "已从\(source)导入：\(appliedParts.joined(separator: "、"))。"
    }

    /// 把 AdaLocal 的有效被控端 token 去重后写入 Keychain；返回实际新增数量。
    /// 非法项与重复项跳过；容量/写入失败抛错，由调用方整体回滚。
    private func migrateMachineTokens(_ rawTokens: [String]) throws -> Int {
        var records = machineTokenRecords
        var migrated = 0
        for raw in rawTokens {
            do {
                records = try MachineTokenStore.importToken(
                    raw, label: "AdaLocal 导入", into: records)
                migrated += 1
            } catch MachineTokenStoreError.invalidToken {
                continue
            } catch MachineTokenStoreError.duplicate {
                continue
            }
        }
        guard migrated > 0 else { return 0 }
        try MachineTokenStore.save(records, to: secretStore)
        machineTokenRecords = records
        syncMachineTokenSummaries()
        return migrated
    }

    private func rollbackConfig(to previous: AppConfig) {
        do {
            try configStore.save(previous)
            config = previous
        } catch {
            log(.warn, "导入", "回滚配置失败：\(error.localizedDescription)")
        }
    }

    private func rollbackClientToken(to previous: String?) {
        do {
            try secretStore.set(previous, account: SecretAccounts.clientToken)
            clientToken = previous
        } catch {
            log(.warn, "导入", "回滚客户端令牌失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 机器别名同步

    /// 单个中继机器别名变更后同步到 relay（直连机器不会调用）。
    private func syncAliasToRelay(key: String, alias: String?) {
        guard let relayURL = URL(string: config.relayURL) else { return }
        guard let token = clientToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            log(.warn, "机器", "未配置中继令牌，别名仅保存在本地")
            return
        }
        scheduleAliasSync(key: key, alias: alias, relayURL: relayURL, token: token,
                          machineTokenHashes: machineTokenHashes)
    }

    /// 启动监控时把本地全部中继机器别名同步一遍（覆盖离线修改与 relay 重启）。
    private func syncAllAliasesToRelay(token: String, relayURL: URL) {
        let directNames = Set(config.directMachines.map(\.name))
        let entries = config.machineAliases.filter { !directNames.contains($0.key) }
        let hashes = machineTokenHashes
        for (key, alias) in entries.sorted(by: { $0.key < $1.key }) {
            scheduleAliasSync(key: key, alias: alias, relayURL: relayURL, token: token,
                              machineTokenHashes: hashes)
        }
    }

    /// 为单台机器启动别名同步任务：失败后按退避间隔持续重试直到成功。
    private func scheduleAliasSync(key: String, alias: String?, relayURL: URL, token: String,
                                   machineTokenHashes: [String]) {
        aliasSyncTasks[key]?.cancel()
        let generation = UUID()
        aliasSyncGenerations[key] = generation
        let client = aliasClient
        let delays = aliasRetryDelays
        aliasSyncTasks[key] = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                do {
                    try await client.setAlias(relayURL: relayURL, token: token,
                                              machineKey: key, alias: alias,
                                              machineTokenHashes: machineTokenHashes)
                    guard let self, self.aliasSyncGenerations[key] == generation else { return }
                    if let alias {
                        self.log(.info, "机器", "已同步别名到中转服务器：\(key) → \(alias)")
                    } else {
                        self.log(.info, "机器", "已通知中转服务器恢复机器原名：\(key)")
                    }
                    self.aliasSyncTasks.removeValue(forKey: key)
                    self.aliasSyncGenerations.removeValue(forKey: key)
                    return
                } catch {
                    if Task.isCancelled { return }
                    guard let self, self.aliasSyncGenerations[key] == generation else { return }
                    guard Self.isRetryableAliasSyncError(error) else {
                        self.log(.error, "机器",
                                 "同步别名到中转服务器失败（\(key)，不再重试）："
                                    + error.localizedDescription)
                        self.aliasSyncTasks.removeValue(forKey: key)
                        self.aliasSyncGenerations.removeValue(forKey: key)
                        return
                    }
                    if attempt == 0 {
                        self.log(.warn, "机器",
                                 "同步别名到中转服务器失败，将自动重试：\(error.localizedDescription)")
                    }
                    let delay = delays[min(attempt, delays.count - 1)]
                    attempt += 1
                    do {
                        try await Task.sleep(for: delay)
                    } catch {
                        return
                    }
                }
            }
        }
    }

    /// 别名同步错误分类：网络/超时与可恢复的 HTTP 状态才重试；
    /// 4xx（除 408/425/429）与响应格式/地址错误重试也不会成功。
    private static func isRetryableAliasSyncError(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        guard let clientError = error as? RelayAliasClient.ClientError else { return true }
        switch clientError {
        case .invalidRelayURL, .invalidResponse:
            return false
        case .httpStatus(let code):
            return code == 408 || code == 425 || code == 429 || code >= 500
        }
    }

    // MARK: - 监控装配

    /// 停止旧监控并创建/启动新服务；快照流由单一消费者任务驱动。
    /// RelayMonitorService 的流是一次性的，因此配置变化时整体重建（设计文档 §6.3）。
    private func startMonitor(token: String) {
        stopMonitor()
        guard let url = URL(string: config.relayURL) else {
            fatalError = "relayURL 无效：\(config.relayURL)"
            log(.error, "relay", fatalError ?? "relayURL 无效")
            return
        }
        let service = RelayMonitorService(
            configuration: RelayMonitorService.Configuration(relayURL: url,
                                                            token: token,
                                                            machines: config.machines,
                                                            machineTokenHashes: machineTokenHashes),
            discovery: RelayMachineDiscovery(relayURL: url, token: token,
                                             machineTokenHashes: machineTokenHashes))
        monitor = service
        monitorTask = Task { [weak self] in
            let snapshots = service.snapshots()
            // 启动与消费并行：流以 bufferingNewest(1) 缓冲，不会丢首条快照。
            let startTask = Task { await service.start() }
            for await snapshot in snapshots {
                guard let self else { break }
                self.apply(snapshot)
            }
            startTask.cancel()
            await service.stop()
        }
        if fatalError == Self.missingTokenMessage {
            fatalError = nil
        }
        log(.info, "relay",
            "开始监控 \(config.relayURL)（机器 \(config.machines.count) 台）")
        syncAllAliasesToRelay(token: token, relayURL: url)
    }

    /// 取消快照消费任务并停止服务；服务 stop 幂等，与任务内的收尾可安全并发。
    private func stopMonitor() {
        monitorTask?.cancel()
        monitorTask = nil
        if let monitor {
            Task { await monitor.stop() }
            self.monitor = nil
        }
        // 监控已停止：丢弃 relay/发现快照，避免自动发现的在线行在无 relay 时残留；
        // 重置日志去重状态，下次启动监控时重新记录状态切换。
        snapshot = nil
        lastRelayState = nil
        lastDiscoveryError = nil
        lastDiscoveredCount = nil
    }

    /// 应用一条监控快照；仅当 relay 状态发生切换时写一条日志（避免刷屏）。
    /// internal（非 private）供 UI 层单元测试注入快照。
    func apply(_ snapshot: MonitorSnapshot) {
        self.snapshot = snapshot
        if lastRelayState != snapshot.relay.state {
            lastRelayState = snapshot.relay.state
            var text = "中继状态：\(snapshot.relay.state.displayName)"
            if let error = snapshot.relay.lastError, !error.isEmpty {
                text += "（\(error)）"
            }
            log(.info, "relay", text)
        }
        if lastDiscoveryError != snapshot.discoveryError {
            lastDiscoveryError = snapshot.discoveryError
            if let error = snapshot.discoveryError {
                log(.warn, "relay", "自动发现失败：\(error)")
            }
        }
        let discoveredCount = snapshot.discoveredNames.count
        if lastDiscoveredCount != discoveredCount {
            lastDiscoveredCount = discoveredCount
            log(.info, "relay", "自动发现 \(discoveredCount) 台在线被控机")
        }
    }

    // MARK: - 通用辅助

    /// 更新会话列表（存在则替换、否则插入），保持 updatedAt 降序；
    /// 若更新的正是当前会话，同时刷新 activeSession 上的副本。
    private func upsertSession(_ session: ChatSession) {
        if let index = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[index] = session
        } else {
            sessions.append(session)
        }
        sessions.sort { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt > rhs.createdAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        if activeSession?.id == session.id {
            activeSession = session
        }
    }

    /// 写一条结构化日志（追加后刷新 LogsSheet 数据源）。
    /// - 注意：LogStore.append 内部对文本做全局密钥掩码，调用方不得再拼入敏感值；
    ///   本方法只应在调用方确认文本不含 token/环境变量值时使用。
    private func log(_ level: LogLevel, _ source: String, _ text: String) {
        Task {
            await logStore.append(level: level, source: source, text: text)
            logs = await logStore.snapshot()
        }
    }

    /// 从首条用户消息生成会话标题：换行折叠为空格，取前 40 个字符。
    private static func sessionTitle(from text: String) -> String {
        let collapsed = text.replacingOccurrences(of: "\n", with: " ")
        let prefix = collapsed.prefix(40)
        return prefix.isEmpty ? "新会话" : String(prefix)
    }
}

/// 日志导出的错误类型（中文、可直接展示给用户）。
enum LogExportError: LocalizedError {
    /// 文件系统写入或权限设置失败；String 为完整可读消息。
    case io(String)

    var errorDescription: String? {
        switch self {
        case .io(let message):
            return message
        }
    }
}
