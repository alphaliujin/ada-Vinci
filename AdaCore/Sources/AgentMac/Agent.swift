import Foundation
import AdaProtocol
import AdaTransport

public struct AgentConfig: Sendable {
    public var relayURL: URL
    public var token: String
    public var name: String
    public init(relayURL: URL, token: String, name: String) {
        self.relayURL = relayURL
        self.token = token
        self.name = name
    }
}

public struct AgentOptions: Sendable {
    public var registerTimeout: Duration = .seconds(10)
    public var keepaliveInterval: Duration = .seconds(30)
    public var keepaliveTimeout: Duration = .seconds(60)
    public var backoffBase: Duration = .seconds(1)
    public var backoffMax: Duration = .seconds(60)
    public var backoffJitter: Double = 0.2
    public var dialer: Handshake.Dialer?
    public var statusProbe: Handshake.StatusProbe?
    public var privateIPProvider: @Sendable () -> String? = { AgentLocalNetwork.primaryPrivateIPv4() }
    public var exec: ExecOptions = ExecOptions()
    public init() {}
    public static let `default` = AgentOptions()
}

public actor Agent {
    public nonisolated let logs = LogQueue()
    private let config: AgentConfig
    private let options: AgentOptions
    private var current: Session?
    private var state: RelayState = .stopped
    private var attached = false
    private var clients: Set<String> = []
    private var lastError: String?
    private var stopped = false
    private let traffic = TrafficStats()

    public init(config: AgentConfig, options: AgentOptions = .default) {
        self.config = config
        self.options = options
    }

    public func status() async -> AgentStatus {
        let (bytesIn, bytesOut) = await traffic.snapshot()
        return AgentStatus(state: state,
                           attachedCount: clients.isEmpty ? (attached ? 1 : 0) : clients.count,
                           lastError: lastError,
                           bytesIn: bytesIn,
                           bytesOut: bytesOut)
    }

    public func stop() async {
        stopped = true
        await current?.close()
    }

    public func run() async throws {
        var backoff = Backoff(base: options.backoffBase, max: options.backoffMax, jitter: options.backoffJitter)
        runLoop: while !stopped {
            setState(.connecting)
            do {
                // 每条连接的传输都包装为 CountingTransport，累计上下行字节数。
                let baseDialer = options.dialer ?? Handshake.defaultDialer
                let dialer: Handshake.Dialer = { [traffic] url, headers in
                    let inner = try await baseDialer(url, headers)
                    return CountingTransport(inner, stats: traffic)
                }
                let (session, reg) = try await Handshake.connectAndRegister(
                    baseURL: config.relayURL, endpoint: "agent", token: config.token,
                    role: "agent", machineName: config.name,
                    handler: { [weak self] ch, open in
                        guard let self else { return }
                        try await self.route(ch, open: open)
                    },
                    dialer: dialer, statusProbe: options.statusProbe,
                    privateIP: options.privateIPProvider(),
                    timeout: options.registerTimeout)
                current = session
                if stopped {
                    // stop() 与注册阶段竞态：注册完成时已无 current 可关，
                    // 必须在此收尾，否则 run 会一直阻塞在 waitClosed。
                    await session.close()
                    current = nil
                    break
                }
                backoff.reset()
                attached = reg.attached
                clients.removeAll()
                // 注册成功即视为本次故障已恢复；先清 lastError 再进入 connected，
                // 保证观察到 connected 的调用方同时看到 lastError == nil。
                lastError = nil
                setState(.connected)
                logs.append("已连接 relay，机器名 \(config.name)")

                let keepalive = Task { [weak self] in
                    guard let self else { return }
                    if let error = await Keepalive.loop(
                        session: session,
                        interval: self.options.keepaliveInterval,
                        timeout: self.options.keepaliveTimeout) {
                        if error is CancellationError { return }
                        await self.setError("心跳失败: \(String(describing: error))", level: .warn)
                        await session.close()
                    }
                }
                let events = Task { [weak self] in await self?.eventLoop(session) }
                await session.waitClosed()
                logs.append(level: .warn, "会话断开")
                keepalive.cancel()
                await events.value
                current = nil
                clients.removeAll()
                attached = false
                if stopped { break }
                setState(.reconnecting)
                try await sleepBackoff(&backoff)
            } catch let error as HandshakeError {
                switch error {
                case .unauthorized, .versionMismatch, .machineMismatch:
                    setError("致命错误: \(String(describing: error))", level: .error)
                    setState(.stopped)
                    throw error
                default:
                    setError("连接失败: \(String(describing: error))", level: .warn)
                    if stopped { break runLoop }
                    setState(.reconnecting)
                    // catch 块内抛出的错误不会被同级 catch 捕获：stop() 在退避
                    // 期间置位时，必须在本地消化 sleepBackoff 的 CancellationError，
                    // 否则会逸出 run() 并跳过终止状态。
                    do { try await sleepBackoff(&backoff) } catch is CancellationError { break runLoop }
                }
            } catch is CancellationError {
                break
            } catch {
                if stopped { break runLoop }
                setError("连接失败: \(String(describing: error))", level: .warn)
                setState(.reconnecting)
                // 同上：stop() 中断退避是本 catch 块内部的错误，必须在此收尾。
                do { try await sleepBackoff(&backoff) } catch is CancellationError { break runLoop }
            }
        }
        setState(.stopped)
    }

    private func sleepBackoff(_ backoff: inout Backoff) async throws {
        let total = backoff.next()
        var waited = Duration.zero
        while waited < total {
            if stopped { throw CancellationError() }
            let step = min(total - waited, .milliseconds(100))
            try await Task.sleep(for: step)
            waited += step
        }
    }

    private func eventLoop(_ session: Session) async {
        while true {
            switch await session.nextEvent(timeout: .seconds(86_400)) {
            case .event(let raw):
                guard let object = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
                      let type = object["type"] as? String else { continue }
                if type == "attach", let client = object["client"] as? String {
                    clients.insert(client)
                    attached = false
                    logs.append("客户端接入: \(client)")
                } else if type == "detach", let client = object["client"] as? String {
                    clients.remove(client)
                    attached = false
                    logs.append("客户端断开: \(client)")
                }
            case .timeout:
                continue
            case .closed:
                return
            }
        }
    }

    private func route(_ ch: Channel, open: Data) async throws {
        let payload = try OpenPayload(json: open)
        switch payload.type {
        case .exec:
            Task {
                await MCPServer(channel: ch, registry: .default(exec: options.exec)).serve()
                // serve 结束表示读端已收尾；仍需排空对端在途 DATA 并归还
                // 信用，否则 relay 泵在窗口耗尽后永久阻塞。
                await ch.closeAndDrain()
            }
        case .tcpForward:
            guard let addr = payload.dialAddr else {
                Task { await ch.closeAndDrain(reason: .rejected) }
                return
            }
            Task { [weak self] in
                if let error = await Forward.run(channel: ch, dialAddr: addr) {
                    await self?.setError("tcp-forward: \(String(describing: error))", level: .error)
                }
            }
        }
    }

    private func setState(_ newState: RelayState) {
        guard state != newState else { return }
        state = newState
        logs.append("状态: \(stateLabel(newState))")
    }

    private func stateLabel(_ s: RelayState) -> String {
        switch s {
        case .connecting: "连接中"
        case .connected: "已连接"
        case .reconnecting: "重连中"
        case .stopped: "已停止"
        }
    }

    /// 记录最近错误并写日志：文本自带类别前缀（连接失败/心跳失败/致命错误/tcp-forward），
    /// 级别由调用方按设计 §5.2 归属；不再叠加旧的 `错误: ` 前缀，避免 UI 重复级别标签。
    private func setError(_ text: String, level: LogLevel) {
        lastError = text
        logs.append(level: level, text)
    }
}
