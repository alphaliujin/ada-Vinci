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

/// 应用级状态与动作入口。
@MainActor
public final class AppState: ObservableObject {

    // MARK: - 对视图发布的状态

    /// 当前生效的非敏感配置（启动时从 config.json 加载，保存时整体替换）。
    @Published public private(set) var config: AppConfig
    /// 最近一次监控快照；监控未启动时为 nil。
    @Published public private(set) var snapshot: MonitorSnapshot?
    /// 历史会话列表（按 updatedAt 降序）。
    @Published public private(set) var sessions: [ChatSession] = []
    /// 当前打开的会话；nil 表示尚未开始任何会话。
    @Published public private(set) var activeSession: ChatSession?
    /// 待用户确认的权限请求（sheet 数据源）；由 PermissionCoordinator 的
    /// updates() 流驱动。声明为可写以支持 `.sheet(item:)` 的展示生命周期绑定。
    @Published public var permissionRequest: PermissionRequest?
    /// 启动级错误（缺 token、配置损坏等）：主窗口顶部常驻横幅，不阻塞浏览。
    @Published public private(set) var fatalError: String?
    /// 内存中的结构化日志（LogsSheet 展示）。
    @Published public private(set) var logs: [LogEntry] = []

    /// 会话控制器（视图直接观察它的 messages/streaming/state 等状态）。
    public let chatController: ChatController

    // MARK: - 依赖

    private let configStore: ConfigStore
    private let secretStore: any SecretStoring
    private let transcriptStore: TranscriptStore
    private let logStore: LogStore
    private let coordinator: PermissionCoordinator

    // MARK: - 内部状态

    /// relay 监控服务；配置变化（URL/token/机器清单）时整体重建。
    private var monitor: RelayMonitorService?
    /// 消费监控快照的任务。
    private var monitorTask: Task<Void, Never>?
    /// 消费权限请求流的任务。
    private var permissionTask: Task<Void, Never>?
    /// Keychain 中的 relay client token；nil 表示尚未配置。
    private var clientToken: String?
    /// start() 幂等守卫（窗口重建时可能被重复调用）。
    private var hasStarted = false
    /// 记录「上次快照的 relay 状态」，用于只在状态切换时写日志。
    private var lastRelayState: RelayState?

    /// 缺少 token 时的固定提示；导入/保存后据此清除同一条横幅。
    private static let missingTokenMessage =
        "尚未配置 relay client token：请打开设置填写，或使用侧栏「导入」读取既有配置。"

    // MARK: - 初始化

    /// 创建应用状态；全部依赖可注入（默认指向真实路径/钥匙串）。
    public init(configStore: ConfigStore = ConfigStore(url: AppPaths.configURL),
                secretStore: any SecretStoring = KeychainSecretStore(),
                transcriptStore: TranscriptStore = TranscriptStore(
                    directory: AppPaths.sessionsDirectory),
                logStore: LogStore = LogStore(
                    capacity: 2000,
                    fileURL: AppPaths.supportDirectory.appendingPathComponent("logs.ndjson")),
                coordinator: PermissionCoordinator = PermissionCoordinator()) {
        self.configStore = configStore
        self.secretStore = secretStore
        self.transcriptStore = transcriptStore
        self.logStore = logStore
        self.coordinator = coordinator
        self.config = AppConfig()
        let chat = ChatController(coordinator: coordinator,
                                  transcriptStore: transcriptStore,
                                  logStore: logStore,
                                  secretStore: secretStore)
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
        sessions = transcriptStore.list()
        startPermissionUpdates()
        reloadLogs()

        if let token = clientToken, !token.isEmpty {
            startMonitor(token: token)
        } else {
            fatalError = Self.missingTokenMessage
            log(.warn, "应用", Self.missingTokenMessage)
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
            fatalError = "读取 relay token 失败：\(error.localizedDescription)"
            log(.error, "钥匙串", fatalError ?? "读取 relay token 失败")
        }
    }

    // MARK: - 会话操作

    /// 新建会话：创建「新会话」记录并立即启动 CLI，输入区随即可用。
    public func newChat() {
        let now = Date()
        let session = ChatSession(title: "新会话",
                                  createdAt: now,
                                  updatedAt: now,
                                  messages: [])
        do {
            try transcriptStore.save(session)
        } catch {
            log(.error, "会话", "新建会话落盘失败：\(error.localizedDescription)")
        }
        upsertSession(session)
        activeSession = session
        beginChat(session)
        log(.info, "会话", "新建会话 \(session.id.uuidString.lowercased())")
    }

    /// 打开历史会话：以 --resume 语义启动新进程（设计文档 §6.9）。
    ///
    /// 点击拦截范围收窄为「同一会话且进程仍在运行或正在启动」：仅此时忽略点击，
    /// 避免误杀进行中的轮次；其余状态（idle / stopped / failed）一律重新 begin，
    /// 作为失败后的直接重试入口（例如缺 token/CLI 启动失败、补齐后在侧栏点回原会话）。
    /// 会话消息随传入的 session 原样带回归约器，resumeID 路径保持不变。
    public func open(_ session: ChatSession) {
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
        Task { [chatController] in
            await chatController.begin(session: session, config: config, token: token)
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

        // 目标校验：会话正在切换时，控制器里的进程属于旧会话，不能发送。
        guard chatController.sessionID == session.id, chatController.state == .running else {
            let reason = chatController.sessionID == session.id
                ? "Claude 进程未运行（\(chatController.state.displayText)）"
                : "会话正在切换"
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

    /// 退出应用。
    public func quit() {
        NSApplication.shared.terminate(nil)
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

    // MARK: - 监控与配置

    /// 保存配置：校验并落盘 → 替换内存配置 → 用新 relay 地址/机器清单重建监控。
    /// 日志只包含 relay 地址与机器名，绝不包含 token 或环境变量值。
    public func save(config newConfig: AppConfig) {
        do {
            try configStore.save(newConfig)
            config = newConfig
            log(.info, "配置",
                "已保存配置（relay：\(newConfig.relayURL)，机器："
                + (newConfig.machines.isEmpty ? "无" : newConfig.machines.joined(separator: ", "))
                + "）")
            if let token = clientToken, !token.isEmpty {
                startMonitor(token: token)
            }
        } catch {
            fatalError = "保存配置失败：\(error.localizedDescription)"
            log(.error, "配置", fatalError ?? "保存配置失败")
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

    /// 测试连接/手动刷新一次监控快照（设置页「测试连接」与侧栏刷新共用）。
    public func testConnection() {
        guard let monitor else {
            log(.warn, "relay", "监控服务未启动（缺少 token）")
            return
        }
        Task { await monitor.refreshNow() }
        log(.info, "relay", "已触发连接测试")
    }

    /// 刷新全部被控机器的在线状态。
    public func refreshMachines() {
        guard let monitor else {
            log(.warn, "机器", "监控服务未启动（缺少 token）")
            return
        }
        log(.info, "机器", "手动刷新机器状态")
        Task { await monitor.refreshNow() }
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

    /// 订阅日志快照（LogsSheet 打开/刷新时调用）。
    public func reloadLogs() {
        Task {
            logs = await logStore.snapshot()
        }
    }

    // MARK: - 兼容导入

    /// 从 AdaLocal 的 config.json 导入 relay 地址、机器清单与 client token。
    /// - Returns: 面向用户的结果文案（成功或失败原因，均不含 token 值）。
    @discardableResult
    public func importFromAdaLocal() -> String {
        do {
            let imported = try ConfigImporter.fromAdaLocal()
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
        var appliedParts: [String] = []
        if let relayURL = imported.relayURL, !relayURL.isEmpty {
            updated.relayURL = relayURL
            appliedParts.append("relay 地址")
        }
        if !imported.machines.isEmpty {
            updated.machines = imported.machines
            appliedParts.append("机器清单")
        }
        if let token = imported.clientToken, !token.isEmpty {
            do {
                try secretStore.set(token, account: SecretAccounts.clientToken)
                clientToken = token
                appliedParts.append("client token")
            } catch {
                log(.error, "导入", "写入 client token 失败：\(error.localizedDescription)")
            }
        }
        guard !appliedParts.isEmpty else {
            return "没有从\(source)中找到可导入的字段（relayURL / machines / clientToken）。"
        }
        do {
            try configStore.save(updated)
            config = updated
        } catch {
            return "导入失败：配置校验未通过：\(error.localizedDescription)"
        }
        if let token = clientToken, !token.isEmpty {
            startMonitor(token: token)
            if fatalError == Self.missingTokenMessage {
                fatalError = nil
            }
        }
        log(.info, "导入", "已从\(source)导入：\(appliedParts.joined(separator: "、"))（不回显 token）")
        return "已从\(source)导入：\(appliedParts.joined(separator: "、"))。"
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
                                                            machines: config.machines))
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
    }

    /// 取消快照消费任务并停止服务；服务 stop 幂等，与任务内的收尾可安全并发。
    private func stopMonitor() {
        monitorTask?.cancel()
        monitorTask = nil
        if let monitor {
            Task { await monitor.stop() }
            self.monitor = nil
        }
    }

    /// 应用一条监控快照；仅当 relay 状态发生切换时写一条日志（避免刷屏）。
    private func apply(_ snapshot: MonitorSnapshot) {
        self.snapshot = snapshot
        if lastRelayState != snapshot.relay.state {
            lastRelayState = snapshot.relay.state
            var text = "中继状态：\(snapshot.relay.state.displayName)"
            if let error = snapshot.relay.lastError, !error.isEmpty {
                text += "（\(error)）"
            }
            log(.info, "relay", text)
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
