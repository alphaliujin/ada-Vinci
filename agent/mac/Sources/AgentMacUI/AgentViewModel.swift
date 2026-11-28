import Foundation
import AppKit
import Combine
import AgentMac
import AdaTransport

@MainActor
public final class AgentViewModel: ObservableObject {
    @Published public private(set) var status = AgentStatus(state: .stopped)
    @Published public private(set) var logs: [LogEntry] = []
    @Published public private(set) var configError: String?
    @Published public private(set) var runtimeError: String?
    @Published public private(set) var machineName = ""

    private var agent: Agent?
    private var runTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var runID = 0
    private let configURL: URL

    public init(configURL: URL = ConfigLoader.defaultURL) {
        self.configURL = configURL
        startRefreshLoop()
        startAgent()
    }

    public var configPath: String { configURL.path }

    public func startAgent() {
        stopAgent()
        runID += 1
        runtimeError = nil
        do {
            let cfg = try ConfigLoader.load(from: configURL)
            guard let url = URL(string: cfg.relayURL) else {
                throw ConfigError.invalid(configURL, "relayURL 无效")
            }
            configError = nil
            machineName = cfg.name
            let agent = Agent(config: AgentConfig(relayURL: url, token: cfg.token, name: cfg.name))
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

    public func reload() {
        startAgent()
    }

    public func quit() {
        stopAgent()
        NSApplication.shared.terminate(nil)
    }

    private func stopAgent() {
        runTask?.cancel()
        runTask = nil
        if let agent { Task { await agent.stop() } }
        agent = nil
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
