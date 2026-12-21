// ChatController.swift
// 单个活跃会话的视图模型：把 ClaudeProcessService 的事件流归约为界面状态，
// 并负责会话转录的节流落盘（设计文档 §6.5 / §6.9 / §7.2）。
//
// 职责：
// - begin(session:config:token:)：完成一次会话启动的全部准备（定位 CLI、
//   生成会话级 MCP 配置、叠加环境变量、组装 LaunchSpec），并把进程事件
//   桥接回 MainActor；
// - 维护发布给 SwiftUI 的状态：messages / streamingText / streamingThinking /
//   toolProgress / state / rawEvents / focusMachine / model / actionableError /
//   actionNotice；
// - 会话持久化：begin 载入历史消息，事件推进后按 0.5 秒节流写入 TranscriptStore，
//   shutdown 时立即写入；写入成功后通过 onSessionUpdate 通知 AppState 刷新侧栏；
// - 认证失败（result 文本包含 "Not logged in"）转为可操作的 actionableError。
//
// 并发语义：
// - 类本身 @MainActor：全部发布状态只在主线程读写；
// - 进程事件在任意线程到达，事件闭包内部一律 `Task { @MainActor ... }` 跳回；
// - 每次 begin 递增「会话代际」，迟到的旧进程事件（尤其是 stop 触发的一次性
//   .stopped）按代际丢弃，避免把新会话的状态改回已结束；
// - 不使用 try! / 强制解包；外部输入（路径、JSON、密钥）全部走可选绑定。

import Darwin
import Foundation
import SwiftUI
import AdaControllerCore

/// 一个活跃 Claude 会话的控制器（同一时刻只有一个）。
@MainActor
public final class ChatController: ObservableObject {

    // MARK: - 对视图发布的状态

    /// 当前会话的完整消息列表（含历史消息、用户轮次与归约产物）。
    @Published public private(set) var messages: [ChatMessage] = []
    /// 尚未被完整 assistant 文本替换的流式文本缓冲。
    @Published public private(set) var streamingText: String = ""
    /// 尚未被完整思考块替换的流式思考缓冲。
    @Published public private(set) var streamingThinking: String = ""
    /// 运行中的工具进度：tool_use id → 已用秒数。
    @Published public private(set) var toolProgress: [String: Int] = [:]
    /// 子进程生命周期状态。
    @Published public private(set) var state: ClaudeProcessState = .idle
    /// 当前轮次是否仍在执行：为 true 时禁止再次发送（输入框仍可编辑）。
    @Published public private(set) var isTurnActive = false {
        didSet { sessionLog.setTurnActive(isTurnActive) }
    }
    /// 原始事件文本（最近 500 条，已掩码、按条截断），供「原始事件」面板排查。
    @Published public private(set) var rawEvents: [String] = []
    /// 当前关注机器（随用户消息写入 CLI，协助模型选择目标机器）。
    @Published public private(set) var focusMachine: String?
    /// 当前模型名；nil 表示使用 CLI 默认。
    @Published public private(set) var model: String?
    /// 可操作的错误提示（例如未登录）；界面以内联横幅展示，可关闭。
    @Published public private(set) var actionableError: String?
    /// 操作失败提示（中断 / 模型切换 / 权限模式切换未获 CLI 确认）；
    /// 界面以内联横幅展示，可关闭，不阻塞输入。
    @Published public private(set) var actionNotice: String?
    /// 直连操作待审批请求（专属 sheet 数据源）；nil 表示无待确认项。
    @Published public private(set) var directActionRequest: DirectActionRequest?

    /// 当前（或最近一次）会话的内部副本；持久化时以它为基础。
    public private(set) var activeSession: ChatSession?

    /// 当前会话使用的智能体（无会话时为 Claude）。
    public var agentKind: AgentKind { activeSession?.agentKind ?? .claude }
    /// 当前会话智能体的展示名称。
    public var agentDisplayName: String { agentKind.displayName }

    /// 结构化日志来源（按当前会话智能体）。
    private var logSource: String { agentKind.logSource }
    /// stderr 日志来源（按当前会话智能体）。
    private var stderrLogSource: String { agentKind == .hermes ? "hermes stderr" : "claude stderr" }

    /// 会话落盘成功后的回调；AppState 用它刷新侧栏列表与 activeSession。
    /// 标注 @MainActor：回调只在主线程触发，捕获 AppState 的主线程方法安全。
    public var onSessionUpdate: (@MainActor (ChatSession) -> Void)?

    // MARK: - 依赖

    /// 权限询问协调器：既交给进程服务做 can_use_tool 回调，也用于换会话时清空规则。
    private let coordinator: PermissionCoordinator
    /// Claude 子进程服务（每个 ChatController 一个实例，内部支持重复 start）。
    private let claudeService: ClaudeProcessService
    /// Hermes ACP 子进程服务。
    private let hermesService: HermesProcessService
    /// 会话转录存储。
    private let transcriptStore: TranscriptStore
    /// 结构化日志（追加时自动掩码密钥）。
    private let logStore: LogStore
    /// 钥匙串：读取额外环境变量的「值」。
    private let secretStore: any SecretStoring
    /// 会话日志服务（目录/log.md/分片/进度）；由界面直接观察进度。
    public let sessionLog: SessionLogService

    // MARK: - 内部状态

    /// 事件归约器；messages 是它的追加投影（历史消息在 begin 时已单独载入）。
    private var reducer = ChatEventReducer()
    /// 0.5 秒节流保存任务；在途期间不再重建，保证长轮次也按期落盘。
    private var saveTask: Task<Void, Never>?
    /// 会话代际：每次 begin 递增，旧会话的迟到事件据此丢弃。
    private var generation = 0
    /// 应用退出已开始：此后任何 begin 都必须直接放弃，避免退出后再拉起子进程。
    private var shutdownRequested = false
    /// 当前进程服务的会话令牌与类型；shutdown 只停止这个会话。
    private var serviceSessionToken: Int?
    private var activeServiceKind: AgentKind = .claude
    /// 最近一次 begin 请求的目标会话 id（在首个 await 之前同步写入）。
    /// AppState 删除会话时据此判断控制器是否正为被删会话启动，
    /// 避免误伤「正在切换到另一个会话」的在途 begin。
    public private(set) var requestedSessionID: UUID?
    /// 已请求删除的会话 id：其迟到的 persistNow 被丢弃，避免删除后的文件被写回。
    private var deletionSuppressedIDs: Set<UUID> = []
    /// 进程事件桥的写入端：service 线程同步 yield，消费者在主线程顺序应用，
    /// 保证 reducer 收到的事件严格按 CLI 输出顺序（避免多 Task 乱序）。
    private var eventContinuation: AsyncStream<ClaudeProcessEvent>.Continuation?
    /// 进程事件桥的单一消费者任务。
    private var eventTask: Task<Void, Never>?
    /// 直连操作审批门闩与本地通道（仅绑定直连机器的会话创建）。
    private var directApproval: DirectActionApproval?
    /// 创建审批门闩时绑定的会话 ID（shutdown 时 requestedSessionID 已是新会话）。
    private var directApprovalSessionID: UUID?
    private var directServer: DirectActionServer?
    private var directApprovalDirectory: URL?
    private var directActionTask: Task<Void, Never>?

    /// 运行中工具单条原始事件的最大展示长度（防止超大输出撑爆内存）。
    private let rawEventLimit = 20_000

    /// 创建控制器。
    ///
    /// 全部依赖可注入（测试/预览传入内存实现），默认使用钥匙串与
    /// Application Support 下的真实目录。
    public init(coordinator: PermissionCoordinator = PermissionCoordinator(),
                transcriptStore: TranscriptStore = TranscriptStore(
                    directory: AppPaths.sessionsDirectory),
                logStore: LogStore = LogStore(
                    capacity: 2000,
                    fileURL: AppPaths.supportDirectory.appendingPathComponent("logs.ndjson")),
                secretStore: any SecretStoring = KeychainSecretStore(),
                sessionLog: SessionLogService? = nil,
                interruptTimeout: TimeInterval = 5) {
        let resolvedSessionLog = sessionLog ?? SessionLogService()
        self.coordinator = coordinator
        self.transcriptStore = transcriptStore
        self.logStore = logStore
        self.secretStore = secretStore
        self.sessionLog = resolvedSessionLog
        self.claudeService = ClaudeProcessService(prompting: coordinator,
                                                  interruptTimeout: interruptTimeout)
        self.hermesService = HermesProcessService(prompting: coordinator,
                                                  requestTimeout: interruptTimeout)
        resolvedSessionLog.errorHandler = { [weak self] message in
            self?.log(.error, "会话日志", message)
        }
    }

    // MARK: - 会话启动

    /// 启动（或恢复）一个会话。
    ///
    /// 流程：停掉旧会话 → 载入历史消息并重置发布状态 → 定位 claude CLI →
    /// （绑定会话）校验随包 helper → 写会话级 MCP 配置（0600）→ 组装环境与参数 →
    /// 启动子进程并把事件桥接回主线程。
    /// 本机会话写空 MCP 配置且不启动 helper；绑定会话的 helper 只接受会话绑定列表。
    /// 任一准备步骤失败都以 `.failed(可操作文案)` 收尾，不启动进程、不崩溃。
    public func begin(session: ChatSession, config: AppConfig, token: String,
                      machineAliases: [String: String] = [:]) async {
        // 退出已开始：即使 begin Task 在 shutdown 之后才被调度，也不得再启动进程。
        guard !shutdownRequested else { return }
        // 0. 先递增代际：此后旧进程的任何迟到事件都会被本轮 begin 丢弃。
        generation += 1
        let currentGeneration = generation
        requestedSessionID = session.id

        // 关闭旧事件桥（旧 service 的后续输出直接丢弃，不再触达 UI）。
        eventContinuation?.finish()
        eventContinuation = nil
        eventTask?.cancel()
        eventTask = nil

        // 1. 收尾旧会话（持久化 + 停止进程），并清空上一会话的权限规则。
        await shutdown()
        await coordinator.cancelAll()
        await coordinator.resetSessionRules()
        // 若等待期间又有新的 begin 抢占（连续点击新建/打开），本轮作废。
        guard generation == currentGeneration else { return }

        // 2. 重置全部发布状态；历史消息原样载入，归约器重新开始。
        activeSession = session
        messages = session.messages
        reducer = ChatEventReducer()
        streamingText = ""
        streamingThinking = ""
        toolProgress = [:]
        rawEvents = []
        actionableError = nil
        actionNotice = nil
        focusMachine = nil
        model = session.agentKind == .claude ? config.model : nil
        state = .starting
        isTurnActive = false

        // 会话绑定在本轮启动时固定：空列表是本机会话（不加载 ada MCP），
        // 非空时 helper 只接受绑定列表内的 machine。绑定来源是会话本身，而不是
        // 当前全局机器清单，避免会话运行期间改设置导致权限漂移。
        let boundMachines = MachineNames.normalized(session.boundMachines)
        startSessionLog(for: session, logPath: config.sessionLogPath)
        let sessionBinding: SessionBinding
        do {
            sessionBinding = try SessionBinding.resolve(session: session, config: config)
        } catch {
            fail(error.localizedDescription)
            return
        }

        // 直连凭据前置检查：密码认证但钥匙串无密码时 fail fast，不带坏绑定启动。
        for id in sessionBinding.directIDs {
            guard let direct = config.directMachines.first(where: { $0.id == id }) else { continue }
            if direct.usesPassword {
                let stored: String?
                do {
                    stored = try secretStore.get(
                        account: SecretAccounts.directSSHPassword(id: id))
                } catch {
                    fail("读取直连机器「\(direct.name)」的密码失败：\(error.localizedDescription)")
                    return
                }
                if stored?.isEmpty != false {
                    fail("直连机器「\(direct.name)」使用密码认证，但钥匙串中没有密码："
                         + "请删除该机器后重新添加。")
                    return
                }
            }
        }

        // relay 或直连任一存在都需要 ada helper；本机会话完全不加载。
        let needsHelper = sessionBinding.allowsRemoteTools
        let isLocalSession = boundMachines.isEmpty

        // 3. relay token 是 relay 绑定会话 helper 的必需参数；纯直连/本机会话不需要。
        let clientToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if sessionBinding.requiresRelayToken, clientToken.isEmpty {
            fail("本会话绑定了中继机器（"
                 + sessionBinding.relayNames.joined(separator: "、")
                 + "），但尚未配置中继客户端令牌："
                 + "请打开设置填写，或使用侧栏「导入」读取既有配置后重试。")
            return
        }

        // 4. 按会话智能体定位可执行文件（显式路径 → PATH/常见路径 → 登录 shell）。
        let binary: URL?
        switch session.agentKind {
        case .claude:
            binary = await ClaudeBinaryLocator().locate(explicitPath: config.claudeBinaryPath)
        case .hermes:
            binary = await HermesBinaryLocator().locate(explicitPath: config.hermesBinaryPath)
        }
        guard generation == currentGeneration else { return }
        guard let binary else {
            if session.agentKind == .claude {
                fail("未找到 claude CLI：请在设置中指定可执行文件路径，或先安装 Claude Code"
                     + "（终端运行 claude --version 验证可用）。")
            } else {
                fail("未找到 hermes-acp CLI：请在设置中指定可执行文件路径，或先安装 Hermes Agent"
                     + "（终端运行 hermes-acp --version 验证可用）。")
            }
            return
        }
        let isHermes = session.agentKind == .hermes
        let requireRelayApproval = isHermes && config.remoteToolsRequireApproval

        // 5. 随包 helper：本机（无绑定）不加载；relay/直连绑定需要。
        //    由 XcodeGen 拷贝到 Contents/Helpers/ada-mcp。
        let helperURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/ada-mcp", isDirectory: false)
        if needsHelper,
           !FileManager.default.isExecutableFile(atPath: helperURL.path) {
            fail("未找到随包的 ada-mcp helper（Contents/Helpers/ada-mcp）："
                 + "请重新构建或安装完整的 ADA-controller.app。")
            return
        }

        // 6. 会话级 MCP 配置：目录 0700，文件 0600。
        //    - 绑定会话：写 helper 配置与指向 helper 的 MCP 声明；
        //    - 本机会话：写空 MCP 声明，并清掉可能遗留的 helper 配置。
        let sessionDirectory = AppPaths.mcpDirectory
            .appendingPathComponent(session.id.uuidString.lowercased(), isDirectory: true)
        let helperConfigURL = sessionDirectory.appendingPathComponent("helper-config.json")
        let mcpConfigURL = sessionDirectory.appendingPathComponent("mcp-config.json")
        // 审批 socket 路径在启动时用 mkdtemp 生成（0700 私有目录），避免 /tmp
        // 可预测路径与 bind→chmod 窗口；实际值在需要审批服务时再填充。
        var approvalSocketPath: String?
        let helperDirectMachines: [HelperDirectMachine] = sessionBinding.directIDs.compactMap { id in
            config.directMachines.first(where: { $0.id == id }).map {
                HelperDirectMachine(id: $0.id, name: $0.name, host: $0.host)
            }
        }
        do {
            try FileManager.default.createDirectory(
                at: sessionDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            if !needsHelper {
                if !isHermes {
                    try MCPConfigBuilder.writeEmptyMCPConfig(to: mcpConfigURL)
                } else if FileManager.default.fileExists(atPath: mcpConfigURL.path) {
                    try FileManager.default.removeItem(at: mcpConfigURL)
                }
                if FileManager.default.fileExists(atPath: helperConfigURL.path) {
                    do {
                        try FileManager.default.removeItem(at: helperConfigURL)
                    } catch {
                        // 本会话不会读取该文件；失败只记日志，不阻塞启动。
                        log(.warn, "会话", "清理旧 helper 配置失败：\(error.localizedDescription)")
                    }
                }
            } else {
                let machineTokenHashes: [String]
                do {
                    machineTokenHashes = MachineTokenStore.hashes(
                        try MachineTokenStore.load(from: secretStore))
                } catch {
                    fail("读取被控端 token 失败：\(error.localizedDescription)")
                    return
                }
                await stopDirectApproval()
                guard generation == currentGeneration else { return }
                let needsApprovalServer = !sessionBinding.directIDs.isEmpty || requireRelayApproval
                if needsApprovalServer {
                    let approval = DirectActionApproval()
                    await approval.beginSession(session.id)
                    let stream = await approval.updates()
                    guard generation == currentGeneration else {
                        await approval.endSession(session.id)
                        return
                    }
                    let socket = Self.makeApprovalSocket()
                    approvalSocketPath = socket.path
                    let server = DirectActionServer(
                        socketPath: socket.path,
                        sessionID: session.id,
                        allowedMachines: Set(sessionBinding.directIDs),
                        machineProvider: { id in
                            config.directMachines.first(where: { $0.id == id })
                        },
                        approval: approval,
                        executor: makeDirectExecutor(config: config),
                        allowedRelayMachines: Set(sessionBinding.relayNames),
                        trustedHelperPath: helperURL.path)
                    do {
                        try await server.start()
                    } catch {
                        try? FileManager.default.removeItem(at: socket.directory)
                        throw error
                    }
                    guard generation == currentGeneration else {
                        await server.stop()
                        await approval.endSession(session.id)
                        try? FileManager.default.removeItem(at: socket.directory)
                        return
                    }
                    directApproval = approval
                    directApprovalSessionID = session.id
                    directServer = server
                    directApprovalDirectory = socket.directory
                    directActionTask = Task { [weak self] in
                        for await request in stream {
                            guard let self else { break }
                            self.directActionRequest = request
                        }
                    }
                }
                let boundAliases = machineAliases.filter {
                    boundMachines.contains($0.key)
                }
                try MCPConfigBuilder.writeHelperConfig(
                    to: helperConfigURL,
                    relayURL: config.relayURL,
                    clientToken: clientToken,
                    machines: sessionBinding.relayNames,
                    machineTokenHashes: machineTokenHashes,
                    directMachines: helperDirectMachines,
                    approvalSocket: approvalSocketPath,
                    requireRelayApproval: requireRelayApproval,
                    machineAliases: boundAliases)
                if !isHermes {
                    try MCPConfigBuilder.writeMCPConfig(to: mcpConfigURL,
                                                       helperPath: helperURL.path,
                                                       helperConfigPath: helperConfigURL.path)
                } else if FileManager.default.fileExists(atPath: mcpConfigURL.path) {
                    try FileManager.default.removeItem(at: mcpConfigURL)
                }
            }
        } catch {
            // 代际已变化时不能停掉新 begin 建立的审批服务/状态。
            if generation == currentGeneration {
                await stopDirectApproval()
                fail("生成 MCP 配置失败：\(error.localizedDescription)")
            }
            return
        }

        // 7. 工作目录：配置覆盖优先，否则使用应用默认 workspace。
        let workspaceURL = Self.workspaceURL(for: config)
        do {
            // 只对「新建」目录应用 0700；已存在的目录不改动权限（可能属于用户）。
            try FileManager.default.createDirectory(
                at: workspaceURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch {
            fail("无法创建会话工作目录：\(workspaceURL.path)：\(error.localizedDescription)")
            return
        }

        // 8. 环境变量：清理嵌套 Claude 会话变量 → 合并钥匙串中的额外环境变量值 →
        //    合并配置里的内存值（仅非空）。任何值都不写入日志，只记录键名。
        var environment = ClaudeEnvironment.sanitized(ProcessInfo.processInfo.environment)
        var injectedKeys: [String] = []
        do {
            if let json = try secretStore.get(account: SecretAccounts.claudeEnvironment) {
                let values = try EnvironmentSecrets.decode(json)
                environment.merge(values) { _, keychainValue in keychainValue }
                injectedKeys.append(contentsOf: values.keys)
            }
        } catch {
            // 钥匙串损坏不阻塞启动：模型仍可用 CLI 自身登录态工作。
            log(.warn, "环境", "读取钥匙串环境变量失败：\(error.localizedDescription)")
        }
        for (key, value) in config.environment where !value.isEmpty {
            environment[key] = value
            injectedKeys.append(key)
        }
        if !injectedKeys.isEmpty {
            log(.info, "环境", "已注入 \(injectedKeys.count) 个环境变量（仅记录键名）："
                + injectedKeys.sorted().joined(separator: ", "))
        }

        // 9. 组装启动参数与选项。
        let bindingText = isLocalSession
            ? "本机会话"
            : "绑定 " + boundMachines.joined(separator: "、")
        let permissionMode: PermissionMode = config.remoteToolsRequireApproval ? .ask : .bypass
        let spec: LaunchSpec
        let hermesOptions: HermesLaunchOptions?
        switch session.agentKind {
        case .claude:
            let options = ClaudeLaunchOptions(
                binary: binary,
                mcpConfigPath: mcpConfigURL.path,
                permissionMode: permissionMode,
                remoteToolsRequireApproval: config.remoteToolsRequireApproval,
                inheritUserSettings: config.inheritUserSettings,
                model: config.model,
                effort: config.effort,
                agent: config.agent,
                sessionID: UUID().uuidString.lowercased(),
                resumeID: session.claudeSessionID,
                machines: boundMachines,
                hasDirectMachines: !sessionBinding.directIDs.isEmpty,
                customSystemPrompt: config.customSystemPrompt)
            spec = LaunchSpec(executable: binary,
                              arguments: ClaudeArgumentsBuilder.arguments(for: options),
                              environment: environment,
                              currentDirectory: workspaceURL)
            hermesOptions = nil
            log(.info, logSource,
                "启动会话 \(session.id.uuidString.lowercased())：\(binary.path)"
                + "（权限模式 \(permissionMode.cliValue)，\(bindingText)，"
                + (session.claudeSessionID == nil ? "新会话" : "恢复会话") + "）")
        case .hermes:
            let options = HermesLaunchOptions(
                resumeSessionID: session.hermesSessionID,
                mcpServers: needsHelper
                    ? [HermesMCPServer(name: "ada",
                                       command: helperURL.path,
                                       args: ["--config", helperConfigURL.path])]
                    : [],
                contextPrompt: AgentPromptBuilder.systemPrompt(
                    agent: .hermes,
                    boundMachines: boundMachines,
                    hasDirectMachines: !sessionBinding.directIDs.isEmpty,
                    customSystemPrompt: config.customSystemPrompt),
                autoApprovePermissions: !config.remoteToolsRequireApproval)
            spec = LaunchSpec(executable: binary,
                              arguments: [],
                              environment: environment,
                              currentDirectory: workspaceURL)
            hermesOptions = options
            log(.info, logSource,
                "启动会话 \(session.id.uuidString.lowercased())：\(binary.path)"
                + "（\(bindingText)，"
                + (session.hermesSessionID == nil ? "新会话" : "恢复会话") + "）")
        }

        // 10. 建立事件桥并启动进程。
        //     service 在任意线程同步发出事件；这里写入 AsyncStream（无界缓冲），
        //     由唯一的 MainActor 任务按到达顺序消费，reducer 永远不会乱序。
        //     闭包只捕获 Sendable 的 continuation，不跨线程访问 MainActor 状态。
        let (eventStream, continuation) = AsyncStream<ClaudeProcessEvent>.makeStream(
            bufferingPolicy: .unbounded)
        eventContinuation = continuation
        eventTask = Task { [weak self] in
            for await event in eventStream {
                guard let self else { return }
                self.handle(event, generation: currentGeneration)
            }
        }
        let sink: @Sendable (ClaudeProcessEvent) -> Void = { event in
            continuation.yield(event)
        }
        // 再次校验代际：准备阶段若被更新的 begin 取代，则不再启动进程。
        guard generation == currentGeneration else {
            continuation.finish()
            return
        }
        let serviceSession: Int?
        switch session.agentKind {
        case .claude:
            serviceSession = await claudeService.start(spec, onEvent: sink)
        case .hermes:
            serviceSession = await hermesService.start(
                spec, options: hermesOptions ?? HermesLaunchOptions(), onEvent: sink)
        }
        guard let serviceSession else { return }
        if generation == currentGeneration {
            serviceSessionToken = serviceSession
            activeServiceKind = session.agentKind
        } else {
            // start 期间可能又有新的 begin 或应用退出：只停止本次启动的会话，
            // 不能误停 token 已经变化的新会话。
            switch session.agentKind {
            case .claude: await claudeService.stop(expectedSession: serviceSession)
            case .hermes: await hermesService.stop(expectedSession: serviceSession)
            }
        }
    }

    // MARK: - 输入与会话控制

    /// 发送一条用户文本（仅 running 且上一轮已结束时有效；其它是安全空操作）。
    public func send(_ text: String) {
        guard state == .running else {
            log(.warn, logSource, "进程未运行，忽略发送请求")
            return
        }
        guard !isTurnActive else {
            log(.warn, logSource, "上一轮任务未结束，忽略发送请求")
            return
        }
        isTurnActive = true
        // 消息已被接受：此前的中断/切换失败提示不再适用（设计约定允许清除）。
        actionNotice = nil
        let focus = focusMachine
        let kind = activeSession?.agentKind ?? .claude
        Task { [claudeService, hermesService] in
            switch kind {
            case .claude: await claudeService.send(text: text, focusMachine: focus)
            case .hermes: await hermesService.send(text: text, focusMachine: focus)
            }
        }
    }

    /// 中断当前轮次（不结束会话，设计文档 §6.7）。
    ///
    /// 等待 CLI 回执（控制通道超时默认 5 秒）；失败时以内联横幅提示，
    /// 不再静默丢弃——用户点击「停止生成」后必须知道中断是否生效。
    public func interrupt() {
        guard state == .running else { return }
        let currentGeneration = generation
        log(.info, logSource, "请求中断当前轮次")
        let kind = activeSession?.agentKind ?? .claude
        Task { [weak self, claudeService, hermesService] in
            let confirmed: Bool
            switch kind {
            case .claude: confirmed = await claudeService.interrupt()
            case .hermes: confirmed = await hermesService.interrupt()
            }
            // 等待期间可能已切换会话：迟到的结果不得污染新会话的提示。
            guard let self, self.generation == currentGeneration else { return }
            if confirmed {
                // Claude CLI 接受中断后不会再产出该轮结果，可立即允许下一条消息；
                // Hermes 仍会以 stopReason=cancelled 的 prompt 响应收尾，必须等
                // result 事件到达再解锁，否则紧随其后的发送会在服务层被吞掉。
                if kind == .claude {
                    self.isTurnActive = false
                }
                self.actionNotice = nil
            } else {
                self.actionNotice = "中断未获 CLI 确认，请稍后重试"
                self.log(.warn, logSource, "中断未获 CLI 确认（可能超时），进程仍在运行")
            }
        }
    }

    /// 会话内即时切换模型（控制通道 set_model）。
    ///
    /// 只有 CLI 回执成功后才更新界面上的模型名；失败时保持旧标签并显示
    /// 内联横幅，避免界面声称一个实际未生效的模型切换（设计文档 §6.7）。
    public func setModel(_ model: String) {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let currentGeneration = generation
        log(.info, logSource, "切换模型：\(trimmed)")
        let kind = activeSession?.agentKind ?? .claude
        Task { [weak self, claudeService, hermesService] in
            let confirmed: Bool
            switch kind {
            case .claude: confirmed = await claudeService.setModel(trimmed)
            case .hermes: confirmed = await hermesService.setModel(trimmed)
            }
            guard let self, self.generation == currentGeneration else { return }
            if confirmed {
                self.model = trimmed
                self.actionNotice = nil
            } else {
                self.actionNotice = "模型切换失败：CLI 未确认"
                self.log(.warn, logSource,
                          "模型切换失败：CLI 未确认（保持原模型 \(self.model ?? "默认")）")
            }
        }
    }

    /// 会话内切换权限模式（控制通道 set_permission_mode）。
    /// 失败时以内联横幅提示；成功时清除此前提示。
    public func setPermissionMode(_ mode: PermissionMode) {
        let currentGeneration = generation
        log(.info, logSource, "切换权限模式：\(mode.rawValue)")
        let kind = activeSession?.agentKind ?? .claude
        Task { [weak self, claudeService, hermesService] in
            let confirmed: Bool
            switch kind {
            case .claude: confirmed = await claudeService.setPermissionMode(mode)
            case .hermes: confirmed = await hermesService.setPermissionMode(mode)
            }
            guard let self, self.generation == currentGeneration else { return }
            if confirmed {
                self.actionNotice = nil
            } else {
                self.actionNotice = "权限模式切换失败：CLI 未确认"
                self.log(.warn, logSource, "权限模式切换失败：CLI 未确认（保持原权限模式）")
            }
        }
    }

    /// 设置关注机器；空白视为「不指定」。
    /// 只接受当前会话绑定列表内的机器：本机会话或未绑定机器一律回落为 nil，
    /// 避免界面/消息里出现会话无权操作的机器名。
    public func setFocusMachine(_ machine: String?) {
        let trimmed = machine?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty else {
            focusMachine = nil
            return
        }
        let boundMachines = MachineNames.normalized(activeSession?.boundMachines ?? [])
        focusMachine = boundMachines.contains(trimmed) ? trimmed : nil
    }

    /// 关闭可操作错误横幅。
    public func dismissActionableError() {
        actionableError = nil
    }

    /// 关闭操作失败横幅（中断/模型/权限模式未获 CLI 确认）。
    public func dismissActionNotice() {
        actionNotice = nil
    }

    /// 把 AppState 已写入会话的用户消息同步到内存消息流。
    ///
    /// AppState 负责「先落盘用户轮次」（设计上的写入顺序），这里只做展示同步；
    /// 之后的 persistNow 会以本控制器的 messages 整体覆盖会话文件，两者保持一致。
    public func acceptUserMessage(_ message: ChatMessage) {
        messages.append(message)
        sessionLog.append(message,
                          title: activeSession?.title ?? "",
                          boundMachines: activeSession?.boundMachines ?? [])
    }

    /// 同步会话标题（AppState 在首条用户消息时按设计文档 §6.9 生成标题）。
    public func updateSessionTitle(_ title: String) {
        activeSession?.title = title
        sessionLog.updateTitle(title, boundMachines: activeSession?.boundMachines ?? [])
    }

    /// 启动当前会话的日志记录，并把生成的日志目录名回写到会话转录。
    private func startSessionLog(for session: ChatSession, logPath: String?) {
        sessionLog.beginSession(session, logPath: logPath)
        guard let dirName = sessionLog.directoryName,
              activeSession?.sessionLogDirectory != dirName else { return }
        var updated = activeSession ?? session
        updated.sessionLogDirectory = dirName
        activeSession = updated
        do {
            try transcriptStore.save(updated)
            onSessionUpdate?(updated)
        } catch {
            log(.warn, "会话日志", "回写日志目录名失败：\(error.localizedDescription)")
        }
    }

    /// 当前会话的 App 侧 id；AppState 用它校验「发送目标与当前会话一致」。
    public var sessionID: UUID? {
        activeSession?.id
    }

    // MARK: - 直连审批

    /// 用户允许一次直连操作；UI 只回传请求 ID，参数由门闩冻结。
    /// 先本地关闭 sheet，避免等待后端执行完才消失。
    public func approveDirectAction(requestID: UUID) {
        directActionRequest = nil
        guard let approval = directApproval else { return }
        Task { _ = await approval.approveOnce(requestID: requestID) }
    }

    /// 用户拒绝（或关闭审批界面）一次直连操作。
    public func denyDirectAction(requestID: UUID, reason: String = "用户拒绝") {
        if directActionRequest?.id == requestID {
            directActionRequest = nil
        }
        guard let approval = directApproval else { return }
        Task { await approval.deny(requestID: requestID, reason: reason) }
    }

    /// 审批 sheet 被关闭时按拒绝处理（fail closed）。
    public func dismissDirectActionPrompt() {
        guard let request = directActionRequest else { return }
        denyDirectAction(requestID: request.id)
    }

    /// 直连机器被删除：立即撤销本会话对该 UUID 的授权并拒绝未决请求。
    public func invalidateDirectMachine(id: UUID) {
        guard let approval = directApproval, let server = directServer else { return }
        Task {
            await server.invalidate(machineID: id)
            await approval.cancelAll(machineID: id, reason: "直连机器已删除")
        }
    }

    /// 停止本会话的审批通道并拒绝全部未决请求。
    private func stopDirectApproval() async {
        directActionTask?.cancel()
        directActionTask = nil
        directActionRequest = nil
        if let approval = directApproval, let id = directApprovalSessionID {
            await approval.endSession(id)
        }
        directApproval = nil
        directApprovalSessionID = nil
        if let server = directServer {
            await server.stop()
        }
        directServer = nil
        if let directory = directApprovalDirectory {
            try? FileManager.default.removeItem(at: directory)
            directApprovalDirectory = nil
        }
    }

    /// 为审批 socket 创建 0700 随机目录（mkdtemp），返回目录与 socket 路径。
    private static func makeApprovalSocket() -> (directory: URL, path: String) {
        let base = NSTemporaryDirectory()
        let template = base.hasSuffix("/") ? base + "ada-approval-XXXXXX"
                                            : base + "/ada-approval-XXXXXX"
        var chars = Array(template.utf8CString)
        let dir: String? = chars.withUnsafeMutableBufferPointer { buffer in
            guard let pointer = buffer.baseAddress, mkdtemp(pointer) != nil else { return nil }
            return String(cString: pointer)
        }
        let url: URL
        if let dir {
            url = URL(fileURLWithPath: dir, isDirectory: true)
        } else {
            url = URL(fileURLWithPath: "/tmp/ada-approval-\(UUID().uuidString.lowercased())",
                      isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                     attributes: [.posixPermissions: 0o700])
        }
        return (url, url.appendingPathComponent("s.sock").path)
    }

    /// 构造直连执行器：真实 SSH 执行在 App 进程内完成，helper 不持有凭据。
    private func makeDirectExecutor(config: AppConfig) -> ApprovedDirectActionService {
        let askpass = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/ada-ssh-askpass", isDirectory: false)
        let runner = DirectSSHRunner(
            executor: ProcessSSHExecutor(),
            askpassURL: FileManager.default.isExecutableFile(atPath: askpass.path) ? askpass : nil)
        let secretStore = self.secretStore
        return ApprovedDirectActionService(
            machineProvider: { id in
                config.directMachines.first(where: { $0.id == id })
            },
            passwordProvider: { id in
                guard let machine = config.directMachines.first(where: { $0.id == id }),
                      machine.usesPassword else { return nil }
                return try secretStore.get(account: SecretAccounts.directSSHPassword(id: id))
            },
            runner: runner)
    }

    // MARK: - 停止与持久化

    /// 结束当前会话：取消防抖任务 → 立即落盘 → 停止子进程（有界等待）。
    /// 未启动过时是安全空操作。
    /// - Parameter invalidateStartup: 为 true 时递增代际，使仍在准备阶段的
    ///   begin 作废（应用退出用）；普通会话切换由 begin 自己递增代际。
    public func shutdown(invalidateStartup: Bool = false) async {
        if invalidateStartup {
            shutdownRequested = true
            generation += 1
        }
        await stopDirectApproval()
        saveTask?.cancel()
        saveTask = nil
        persistNow()
        sessionLog.flush()
        let hadSession = activeSession != nil
        let token = serviceSessionToken
        switch activeServiceKind {
        case .claude: await claudeService.stop(expectedSession: token)
        case .hermes: await hermesService.stop(expectedSession: token)
        }
        serviceSessionToken = nil
        // 进程已停止：关闭事件桥，避免消费者任务悬挂。
        eventContinuation?.finish()
        eventContinuation = nil
        eventTask?.cancel()
        eventTask = nil
        sessionLog.finishSession()
        if hadSession {
            log(.info, logSource, "会话已停止")
        }
        // helper-config.json 含 client token 副本：切会话/退出后不再需要，
        // 立即删除；下次打开会话会重新生成。
        if invalidateStartup {
            removeAllSessionConfigs()
        } else {
            removeSessionConfigs(for: activeSession?.id)
        }
    }

    /// 删除单个会话的 MCP/helper 配置目录（含 client token 副本）。
    private func removeSessionConfigs(for id: UUID?) {
        guard let id else { return }
        let directory = AppPaths.mcpDirectory
            .appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            log(.warn, "会话", "清理会话配置失败：\(directory.path)：\(error.localizedDescription)")
        }
    }

    /// 退出时清理全部会话配置目录，避免历史 helper 配置长期残留 token 副本。
    private func removeAllSessionConfigs() {
        let directory = AppPaths.mcpDirectory
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil) else { return }
        for entry in entries {
            do {
                try FileManager.default.removeItem(at: entry)
            } catch {
                log(.warn, "会话", "清理会话配置失败：\(entry.path)：\(error.localizedDescription)")
            }
        }
    }

    /// 删除会话前的同步准备。
    ///
    /// 总是压制该会话的后续落盘（删除后任何迟到的保存都不能把文件写回）；
    /// 仅当控制器当前目标就是该会话时才递增代际，使仍在准备阶段的 begin 作废。
    /// 若另有 begin 正在切换到别的会话，代际保持不变，不打断这次切换。
    public func prepareForDeletion(of id: UUID) {
        deletionSuppressedIDs.insert(id)
        if requestedSessionID == id {
            generation += 1
        }
    }

    /// 删除失败时恢复落盘（进程已停止，会话仍可重新打开或重试删除）。
    public func cancelPreparedDeletion(of id: UUID) {
        deletionSuppressedIDs.remove(id)
    }

    /// 清空当前会话的全部发布状态（删除会话成功后由 AppState 调用）。
    /// 不写盘：转录文件此时已删除，任何迟到的保存都不应再把它写回。
    public func reset() {
        generation += 1
        saveTask?.cancel()
        saveTask = nil
        sessionLog.finishSession()
        eventContinuation?.finish()
        eventContinuation = nil
        eventTask?.cancel()
        eventTask = nil
        activeSession = nil
        requestedSessionID = nil
        messages = []
        streamingText = ""
        streamingThinking = ""
        toolProgress = [:]
        rawEvents = []
        focusMachine = nil
        actionableError = nil
        actionNotice = nil
        model = nil
        reducer = ChatEventReducer()
        state = .idle
        isTurnActive = false
    }

    /// 立即把当前会话写入 TranscriptStore，并通知 AppState。
    /// 会话文件 = 最新消息 + updatedAt + CLI session id + 最近一次 result 汇总。
    public func persistNow() {
        guard var session = activeSession,
              !deletionSuppressedIDs.contains(session.id) else { return }
        session.messages = messages
        session.updatedAt = Date()
        if let result = reducer.lastResult {
            session.usage = UsageSummary(lastCostUSD: result.costUSD,
                                         lastDurationMs: result.durationMs,
                                         lastSessionID: result.sessionID)
            if let identifier = result.sessionID, session.agentKind == .claude {
                session.claudeSessionID = identifier
            }
        }
        do {
            try transcriptStore.save(session)
            activeSession = session
            onSessionUpdate?(session)
        } catch {
            log(.error, "会话", "保存会话失败：\(error.localizedDescription)")
        }
    }

    /// 0.5 秒节流保存：在途期间不重建任务，事件持续推进时也至少每 0.5 秒
    /// 落盘一次。若沿用「每个事件都重置计时器」的防抖，连续 token 会让保存
    /// 永远等不到静默期，崩溃/强退时整轮已显示内容都会丢失。
    private func schedulePersist() {
        guard saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            self.persistNow()
            self.saveTask = nil
        }
    }

    // MARK: - 事件处理

    /// 处理一条进程事件（总在 MainActor 上执行）。
    ///
    /// generation 与当前代际不一致说明事件属于已被替换的旧会话，直接丢弃。
    private func handle(_ event: ClaudeProcessEvent, generation eventGeneration: Int) {
        guard eventGeneration == generation else { return }

        switch event {
        case .stateChanged(let newState):
            state = newState
            if newState != .running { isTurnActive = false }
            switch newState {
            case .starting, .idle:
                break
            case .running:
                log(.info, logSource, "进程已就绪，可发送消息")
            case .stopped(let exitCode):
                let codeText = exitCode.map { "退出码 \($0)" } ?? "退出码未知"
                log(.info, logSource, "进程已退出（\(codeText)）")
                persistNow()
            case .failed(let message):
                log(.error, logSource, message)
                persistNow()
            }

        case .item(let item):
            recordRawItem(item)
            guard case .event(let businessEvent) = item else {
                // permissionRequest / controlRequest 等由控制通道处理，UI 不需要额外动作；
                // 它们已进入 rawEvents，供排查。
                return
            }
            let before = reducer.messages.count
            reducer.apply(businessEvent)
            if reducer.messages.count > before {
                // 归约器只追加消息，取新增的尾部即可（历史消息已在 begin 载入）。
                let added = Array(reducer.messages[before...])
                messages.append(contentsOf: added)
                for message in added {
                    sessionLog.append(message,
                                      title: activeSession?.title ?? "",
                                      boundMachines: activeSession?.boundMachines ?? [])
                }
            }
            streamingText = reducer.streamingText
            streamingThinking = reducer.streamingThinking
            toolProgress = reducer.toolProgress
            // 助手文本、思考与工具调用同样属于用户可见进展：定期落盘，
            // 长轮次中崩溃/强退最多丢一个节流窗口，而不是整轮。
            schedulePersist()

            if case .apiError(let reason) = businessEvent {
                actionableError = "模型 API 连接失败：\(reason)。"
                    + "请检查网络或模型服务；若已恢复，点「终止任务」中断本轮后重新发送。"
                log(.warn, logSource, "模型 API 错误：\(reason)")
            }

            if case .result(let isError, let summary, _, _, _) = businessEvent {
                // 一轮结束（成功或出错）后才允许发送下一条。
                isTurnActive = false
                if isError {
                    let lower = summary.lowercased()
                    if lower.contains("not logged in") {
                        actionableError = "请在终端运行 claude 完成登录，或在此配置 API Key/网关"
                            + "（新增环境变量后请新建会话）。"
                        log(.warn, logSource, "检测到登录状态错误：\(summary)")
                    } else if lower.contains("api error")
                        || lower.contains("can't reach the api")
                        || lower.contains("enotfound")
                        || lower.contains("econnrefused")
                        || lower.contains("api server") {
                        actionableError = "模型 API 不可达：\(summary)。"
                            + "请检查网络/模型网关；若已恢复，点「终止任务」中断本轮后重新发送。"
                        log(.warn, logSource, "模型 API 不可达：\(summary)")
                    }
                }
                schedulePersist()
            }

        case .sessionID(let identifier):
            if activeSession?.agentKind == .hermes {
                activeSession?.hermesSessionID = identifier
                log(.info, logSource, "ACP 会话 id：\(identifier)")
            } else {
                activeSession?.claudeSessionID = identifier
                log(.info, logSource, "CLI 会话 id：\(identifier)")
            }
            schedulePersist()

        case .modelChanged(let newModel):
            model = newModel
            schedulePersist()

        case .stderrLine(let line):
            // LogStore.append 内部会做全局密钥掩码。
            log(.debug, stderrLogSource, line)
        }
    }

    /// 记录一条原始事件（已掩码、单条按 20k 字符截断），只保留最近 500 条。
    private func recordRawItem(_ item: ClaudeStreamItem) {
        let description = String(describing: item)
        let masked = SecretMasker.mask(description)
        let display = Self.truncate(masked, limit: rawEventLimit)
        rawEvents.append(display)
        if rawEvents.count > 500 {
            rawEvents.removeFirst(rawEvents.count - 500)
        }
    }

    // MARK: - 私有辅助

    /// 把失败状态与可操作文案发布出去，并写一条错误日志。
    private func fail(_ message: String) {
        state = .failed(message)
        isTurnActive = false
        log(.error, logSource, message)
    }

    /// 写入一条结构化日志（内存 + NDJSON）；值已在 LogStore 内掩码。
    private func log(_ level: LogLevel, _ source: String, _ text: String) {
        Task { [logStore] in
            await logStore.append(level: level, source: source, text: text)
        }
    }

    /// 计算会话工作目录：配置的 workspacePath（去空白后非空）优先。
    private static func workspaceURL(for config: AppConfig) -> URL {
        if let raw = config.workspacePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return URL(fileURLWithPath: raw, isDirectory: true)
        }
        return AppPaths.workspaceURL
    }

    /// 按字符数截断（避免 500 条超大原始事件占用过多内存）。
    private static func truncate(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + " …（已截断）"
    }
}
