// RelayConnection.swift
// 自 AdaLocal（local/Sources/AdaLocalCore/RelayConnection.swift）原样复制，
// 仅调整文件头注释与模块归属；退避重连、连接代际守卫、PING 心跳与
// waitConnected 语义与 daemon 侧完全一致，控制端直接复用。
//
// 对外类型：RelayState / RelayStatus（监控快照引用）、RelayControlling
// （RelayMonitorService 的可注入协议）与本 actor 实现。

import Foundation
import AdaClient
import AdaProtocol
import AdaTransport

public enum RelayState: String, Sendable {
    case connecting, connected, reconnecting, failed, stopped
}

public struct RelayStatus: Sendable, Equatable {
    public var state: RelayState
    public var lastError: String?
    public init(state: RelayState, lastError: String? = nil) {
        self.state = state
        self.lastError = lastError
    }
}

public protocol RelayOpening: Sendable {
    func openExec(machine: String) async throws -> Channel
    func openForward(machine: String, dialAddr: String) async throws -> Channel
}

public protocol RelayControlling: RelayOpening {
    func run() async
    func stop() async
    func status() async -> RelayStatus
}

public enum RelayConnectionError: Error, Equatable {
    case notConnected
    case closed
}

public actor RelayConnection: RelayControlling {
    private let relayURL: URL
    private let token: String
    private let clientType: String?
    private let machineTokenHashes: [String]
    private let dialer: Handshake.Dialer?
    private let statusProbe: Handshake.StatusProbe?
    private let privateIPProvider: @Sendable () -> String?
    private let registerTimeout: Duration
    private let keepaliveInterval: Duration
    private let keepaliveTimeout: Duration
    private let backoffBase: Duration
    private let backoffMax: Duration
    private let backoffJitter: Double

    private var client: Client?
    // 初始即 .connecting：daemon 先 run() 再 refresh，run 尚未拿到执行权时
    // openExec/openForward 应等待连接就绪，而不是把 .stopped 当作"已停止"快速失败。
    private var state: RelayState = .connecting
    private var lastError: String?
    private var stopped = false
    /// 连接代际：旧连接的迟到心跳失败不得覆盖新连接的状态。
    private var generation = 0

    public init(relayURL: URL, token: String,
                clientType: String? = nil,
                machineTokenHashes: [String] = [],
                dialer: Handshake.Dialer? = nil,
                statusProbe: Handshake.StatusProbe? = nil,
                privateIPProvider: @Sendable @escaping () -> String? = { LocalNetwork.primaryPrivateIPv4() },
                registerTimeout: Duration = .seconds(10),
                keepaliveInterval: Duration = .seconds(30),
                keepaliveTimeout: Duration = .seconds(60),
                backoffBase: Duration = .seconds(1),
                backoffMax: Duration = .seconds(60),
                backoffJitter: Double = 0.2) {
        self.relayURL = relayURL
        self.token = token
        self.clientType = clientType
        self.machineTokenHashes = machineTokenHashes
        self.dialer = dialer
        self.statusProbe = statusProbe
        self.privateIPProvider = privateIPProvider
        self.registerTimeout = registerTimeout
        self.keepaliveInterval = keepaliveInterval
        self.keepaliveTimeout = keepaliveTimeout
        self.backoffBase = backoffBase
        self.backoffMax = backoffMax
        self.backoffJitter = backoffJitter
    }

    public func status() -> RelayStatus { RelayStatus(state: state, lastError: lastError) }

    private func reportKeepaliveFailure(_ error: Error, generation: Int) {
        guard generation == self.generation, !stopped else { return }
        lastError = "心跳失败: \(error)"
    }

    public func stop() async {
        stopped = true
        generation += 1
        await client?.close()
        client = nil
        state = .stopped
    }

    public func run() async {
        var backoff = Backoff(base: backoffBase, max: backoffMax, jitter: backoffJitter)
        while !stopped {
            state = .connecting
            do {
                let client = try await Client.connect(
                    relayURL: relayURL, token: token,
                    dialer: dialer, statusProbe: statusProbe,
                    privateIP: privateIPProvider(), clientType: clientType,
                    machineTokenHashes: machineTokenHashes,
                    timeout: registerTimeout)
                // stop() 可能发生在 connect 等待期间：此时不再发布这条连接，
                // 否则会留下一个无人关闭的会话并让 run 永久等待其关闭。
                if stopped {
                    await client.close()
                    break
                }
                self.client = client
                state = .connected
                lastError = nil
                backoff.reset()
                generation += 1
                let gen = generation
                // 协议 §4 要求两端都发 PING：没有本端心跳与读超时，
                // relay 卡死/链路黑洞时 waitClosed 永不返回，daemon 会一直
                // 显示「已连接」而所有 tools/call 挂起。
                let session = client.session
                let keepalive = Task { [weak self] in
                    guard let self else { return }
                    if let error = await Keepalive.loop(
                        session: session,
                        interval: self.keepaliveInterval,
                        timeout: self.keepaliveTimeout) {
                        if error is CancellationError { return }
                        await self.reportKeepaliveFailure(error, generation: gen)
                        await session.close()
                    }
                }
                await client.session.waitClosed()
                generation += 1
                keepalive.cancel()
                self.client = nil
                if stopped { break }
                state = .reconnecting
                do { try await sleep(backoff.next()) } catch { break }
            } catch let error as HandshakeError {
                lastError = describe(error)
                switch error {
                case .unauthorized, .versionMismatch, .machineMismatch:
                    state = .failed
                    return
                default:
                    if stopped { break }
                    state = .reconnecting
                    do { try await sleep(backoff.next()) } catch { break }
                }
            } catch is CancellationError {
                break
            } catch {
                if stopped { break }
                lastError = String(describing: error)
                state = .reconnecting
                do { try await sleep(backoff.next()) } catch { break }
            }
        }
        state = .stopped
    }

    public func openExec(machine: String) async throws -> Channel {
        try await waitConnected()
        guard let client else { throw RelayConnectionError.notConnected }
        return try await client.openExec(machine: machine)
    }

    public func openForward(machine: String, dialAddr: String) async throws -> Channel {
        try await waitConnected()
        guard let client else { throw RelayConnectionError.notConnected }
        return try await client.openForward(machine: machine, dialAddr: dialAddr)
    }

    private func waitConnected(timeout: Duration = .seconds(10)) async throws {
        if client != nil { return }
        let deadline = ContinuousClock.now + timeout
        while client == nil {
            switch state {
            case .failed, .stopped:
                throw RelayConnectionError.notConnected
            case .connected:
                return
            default:
                break
            }
            if ContinuousClock.now >= deadline { throw RelayConnectionError.notConnected }
            // 取消必须穿透（CancellationError），不能吞掉后忙等。
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func sleep(_ duration: Duration) async throws {
        var waited = Duration.zero
        while waited < duration {
            if stopped { throw CancellationError() }
            let step = min(duration - waited, .milliseconds(100))
            try await Task.sleep(for: step)
            waited += step
        }
    }

    private func describe(_ error: HandshakeError) -> String {
        switch error {
        case .unauthorized(let status): return "认证被拒（HTTP \(status)）"
        case .versionMismatch: return "relay 协议版本不匹配"
        case .machineMismatch: return "机器名与 token 归属不符"
        case .registerTimeout: return "注册超时"
        case .closed: return "连接已断开"
        case .protocolError(let code): return "relay 错误: \(code)"
        }
    }
}
