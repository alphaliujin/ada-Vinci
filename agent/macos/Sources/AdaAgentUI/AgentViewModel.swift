import Foundation
import AppKit
import Combine
import AdaAgent

@MainActor
public final class AgentViewModel: ObservableObject {
    @Published public private(set) var status = AgentStatus(state: .stopped)
    @Published public private(set) var logs: [String] = []
    @Published public private(set) var configError: String?
    @Published public private(set) var machineName = ""

    private var agent: Agent?
    private var runTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private let configURL: URL

    public init(configURL: URL = ConfigLoader.defaultURL) {
        self.configURL = configURL
        startRefreshLoop()
        startAgent()
    }

    public var configPath: String { configURL.path }

    public func startAgent() {
        stopAgent()
        do {
            let cfg = try ConfigLoader.load(from: configURL)
            guard let url = URL(string: cfg.relayURL) else {
                throw ConfigError.invalid(configURL, "relayURL 无效")
            }
            configError = nil
            machineName = cfg.name
            let agent = Agent(config: AgentConfig(relayURL: url, token: cfg.token, name: cfg.name))
            self.agent = agent
            runTask = Task { [weak self] in
                do { try await agent.run() }
                catch { self?.configError = "连接失败: \(error)" }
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
        status = await agent.status()
        logs = agent.logs.snapshot()
    }
}
