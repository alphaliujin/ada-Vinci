import Foundation
import AdaProtocol

public enum OnlineState: String, Sendable {
    case online, offline, unknown
}

public struct MachineStatus: Sendable, Equatable {
    public var name: String
    public var state: OnlineState
    public var channels: Int

    public init(name: String, state: OnlineState, channels: Int) {
        self.name = name
        self.state = state
        self.channels = channels
    }
}

public protocol MachineRouting: Sendable {
    func call(machine: String, token: UUID, tool: String, arguments: Data,
              onOutput: (@Sendable (String, Data) -> Void)?) async throws -> Data
    func cancel(machine: String, token: UUID) async
    func statuses(machines: [String]) async -> [MachineStatus]
    func refresh(machines: [String]) async
    func reapIdle() async
    func shutdown() async
}

public extension MachineRouting {
    /// 默认实现：无状态的 router 无需清理。
    func shutdown() async {}
}

/// 按机器维护 MCP 会话：每台机器最多一个 exec 通道（首次调用时惰性建立），
/// 调用经 MachineSession 串行化；已知机器集合之外的状态由 refresh 探测。
public actor MachineRouter: MachineRouting {
    private let relay: RelayOpening
    private let idleTimeout: Duration
    private var sessions: [String: MachineSession] = [:]
    /// 正在建立中的会话：并发调用共享同一个打开/初始化任务，
    /// 避免 actor 重入导致同一机器打开多条 exec 通道。
    private var opening: [String: Task<MachineSession, Error>] = [:]
    private var states: [String: OnlineState] = [:]
    private var lastUsed: [String: ContinuousClock.Instant] = [:]
    /// 每台机器的在途调用数：reapIdle 不得回收正在执行长命令的会话。
    private var activeCalls: [String: Int] = [:]
    private var stopped = false

    public init(relay: RelayOpening, idleTimeout: Duration = .seconds(60)) {
        self.relay = relay
        self.idleTimeout = idleTimeout
    }

    public func call(machine: String, token: UUID, tool: String, arguments: Data,
                     onOutput: (@Sendable (String, Data) -> Void)?) async throws -> Data {
        activeCalls[machine, default: 0] += 1
        lastUsed[machine] = ContinuousClock.now
        defer {
            let remaining = (activeCalls[machine] ?? 1) - 1
            if remaining <= 0 {
                activeCalls.removeValue(forKey: machine)
            } else {
                activeCalls[machine] = remaining
            }
            lastUsed[machine] = ContinuousClock.now
        }
        do {
            let session = try await session(for: machine)
            let result = try await session.call(token: token, tool: tool, arguments: arguments, onOutput: onOutput)
            states[machine] = .online
            lastUsed[machine] = ContinuousClock.now
            return result
        } catch let error as MachineSessionError {
            // 工具错误是正常的协议响应，通道仍可用，保留会话。
            if case .toolError = error { throw error }
            if let session = sessions.removeValue(forKey: machine) { await session.close() }
            switch error {
            case .unknownMachine: states[machine] = .offline
            case .closed, .protocolError: states[machine] = .unknown
            case .toolError: break
            }
            throw error
        } catch {
            if let session = sessions.removeValue(forKey: machine) { await session.close() }
            states[machine] = .unknown
            throw error
        }
    }

    public func cancel(machine: String, token: UUID) async {
        await sessions[machine]?.cancel(token: token)
    }

    public func statuses(machines: [String]) async -> [MachineStatus] {
        machines.map { name in
            MachineStatus(name: name,
                          state: states[name] ?? (sessions[name] != nil ? .online : .unknown),
                          channels: sessions[name] == nil ? 0 : 1)
        }
    }

    /// 对没有会话的机器做一次临时探测：打开 exec、initialize（5 秒超时）后关闭。
    public func refresh(machines: [String]) async {
        for name in machines {
            if sessions[name] != nil {
                states[name] = .online
                continue
            }
            do {
                let channel = try await relay.openExec(machine: name)
                let session = MachineSession(channel: channel)
                do {
                    try await session.initialize(timeout: .seconds(5))
                    states[name] = .online
                } catch {
                    states[name] = .offline
                }
                await session.close()
            } catch {
                states[name] = .offline
            }
        }
    }

    public func reapIdle() async {
        let now = ContinuousClock.now
        for (name, used) in lastUsed
        where (activeCalls[name] ?? 0) == 0 && now - used > idleTimeout {
            if let session = sessions.removeValue(forKey: name) { await session.close() }
            lastUsed.removeValue(forKey: name)
            if states[name] == .online { states[name] = .unknown }
        }
    }

    public func shutdown() async {
        stopped = true
        for (_, session) in sessions { await session.close() }
        sessions.removeAll()
        opening.removeAll()
        lastUsed.removeAll()
        states.removeAll()
    }

    // MARK: - 会话生命周期

    private func session(for machine: String) async throws -> MachineSession {
        if stopped { throw MachineSessionError.closed }
        if let existing = sessions[machine] { return existing }
        if let pending = opening[machine] {
            let session = try await pending.value
            // shutdown 可能与打开任务并发：停止后不得再登记新会话。
            if stopped {
                await session.close()
                throw MachineSessionError.closed
            }
            return adopt(session, for: machine)
        }

        let relay = self.relay
        let task = Task { () -> MachineSession in
            let channel = try await relay.openExec(machine: machine)
            let session = MachineSession(channel: channel)
            do {
                try await session.initialize()
            } catch {
                await session.close()
                throw error
            }
            return session
        }
        opening[machine] = task
        do {
            let session = try await task.value
            opening[machine] = nil
            if stopped {
                await session.close()
                throw MachineSessionError.closed
            }
            return adopt(session, for: machine)
        } catch {
            opening[machine] = nil
            throw error
        }
    }

    /// 并发等待同一打开任务时，双方拿到的可能是同一会话；以字典为准避免覆盖。
    private func adopt(_ session: MachineSession, for machine: String) -> MachineSession {
        if let existing = sessions[machine] { return existing }
        sessions[machine] = session
        states[machine] = .online
        lastUsed[machine] = ContinuousClock.now
        return session
    }
}
