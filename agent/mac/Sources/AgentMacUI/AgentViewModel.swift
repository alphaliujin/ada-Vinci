import Foundation
import AppKit
import Combine
import AgentMac
import AdaTransport

/// 构造 agent 实例的工厂；测试注入替身，生产默认创建设备 agent。
public typealias AgentFactory = @MainActor (AgentConfig) -> any AgentRunning

@MainActor
public final class AgentViewModel: ObservableObject {
    @Published public private(set) var status = AgentStatus(state: .stopped)
    @Published public private(set) var logs: [LogEntry] = []
    @Published public private(set) var configError: String?
    @Published public private(set) var runtimeError: String?
    @Published public private(set) var machineName = ""
    /// 重载进行中：界面据此禁用按钮，避免重复点击排队出多个实例。
    @Published public private(set) var isReloading = false

    private var agent: (any AgentRunning)?
    private var runTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var runID = 0
    private let configURL: URL
    private let makeAgent: AgentFactory

    public init(configURL: URL = ConfigLoader.defaultURL,
                agentFactory: @escaping AgentFactory = { Agent(config: $0) }) {
        self.configURL = configURL
        self.makeAgent = agentFactory
        startRefreshLoop()
        startAgent()
    }

    public var configPath: String { configURL.path }

    /// 重新加载配置：先等旧实例真正停止，再按磁盘上的最新配置启动新实例。
    /// 旧实例仍在注册同一机器名时启动新实例，会让两者通过 relay 的
    /// 「重连顶替」互相踢下线，客户端通道反复断开。
    public func reload() {
        guard !isReloading else { return }
        isReloading = true
        Task { [weak self] in
            await self?.stopAgent()
            self?.startAgent()
            self?.isReloading = false
        }
    }

    public func quit() {
        Task { [weak self] in
            await self?.stopAgent()
            NSApplication.shared.terminate(nil)
        }
    }

    /// 装载配置并启动 agent；调用方负责先停止上一实例。
    private func startAgent() {
        runID += 1
        runtimeError = nil
        do {
            let cfg = try ConfigLoader.load(from: configURL)
            guard let url = URL(string: cfg.relayURL) else {
                throw ConfigError.invalid(configURL, "relayURL 无效")
            }
            configError = nil
            machineName = cfg.name
            let agent = makeAgent(AgentConfig(relayURL: url, token: cfg.token, name: cfg.name))
            self.agent = agent
            let runID = runID
            runTask = Task { [weak self] in
                do { try await agent.run() }
                catch {
                    guard let self, self.runID == runID else { return }
                    self.runtimeError = Self.runtimeMessage(for: error)
                }
            }
        } catch let error as ConfigError {
            configError = error.message
            machineName = ""
            status = AgentStatus(state: .stopped)
            logs = []
        } catch {
            configError = "配置错误: \(error.localizedDescription)"
        }
    }

    /// 停止当前实例：`stop()` 置位停止标志并关闭会话，正在注册/已连接的
    /// run() 都会据此退出且不再重连，因此 await 它返回后再启动新实例即可
    /// 保证不会有两个实例同时注册。
    private func stopAgent() async {
        let current = agent
        agent = nil
        runTask?.cancel()
        runTask = nil
        if let current { await current.stop() }
        status = AgentStatus(state: .stopped)
    }

    private func startRefreshLoop() {
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func refresh() async {
        guard let agent else { return }
        // 值未变化时不写 @Published，避免 500ms 轮询空转触发菜单栏重绘。
        let status = await agent.status()
        if status != self.status { self.status = status }
        let logs = agent.logs.snapshot()
        if logs != self.logs { self.logs = logs }
    }

    private static func runtimeMessage(for error: Error) -> String {
        guard let error = error as? HandshakeError else {
            return String(describing: error)
        }
        switch error {
        case .unauthorized(let status):
            return "认证被拒（HTTP \(status)），请检查 token"
        case .versionMismatch:
            return "relay 协议版本不匹配"
        case .machineMismatch:
            return "机器名与 token 归属不符"
        case .registerTimeout:
            return "注册超时"
        case .closed:
            return "连接已断开"
        case .protocolError(let code):
            return "relay 错误: \(code)"
        }
    }
}
