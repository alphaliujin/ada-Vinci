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
    /// 在飞的临时探测：重叠 refresh 共享同一任务，避免重复 OPEN。
    private var probeInFlight: [String: Task<OnlineState, Never>] = [:]
    private var stopped = false

    /// 单次 refresh 内最多同时在飞的探测数（滑动窗口：完成一台补一台）。
    private static let maxProbeConcurrency = 3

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
    /// 探测以滑动窗口并发（最多 maxProbeConcurrency 个在飞）；已有会话直接记在线；
    /// 正在建立的会话共享其打开任务；重叠 refresh 共享在飞的探测，不重复 OPEN。
    public func refresh(machines: [String]) async {
        let router = self
        await withTaskGroup(of: Void.self) { group in
            var remaining = machines[...]
            var inFlight = 0
            while inFlight < MachineRouter.maxProbeConcurrency, !remaining.isEmpty {
                let name = remaining.removeFirst()
                inFlight += 1
                group.addTask {
                    await router.probe(machine: name)
                }
            }
            while await group.next() != nil {
                inFlight -= 1
                if !remaining.isEmpty {
                    let name = remaining.removeFirst()
                    inFlight += 1
                    group.addTask {
                        await router.probe(machine: name)
                    }
                }
            }
        }
    }

    /// 单台机器的探测（refresh 内部）。探测不触碰 sessions：
    /// 失败只影响探测本身，绝不影响既有会话。
    private func probe(machine name: String) async {
        if sessions[name] != nil {
            states[name] = .online
            return
        }
        if let pending = opening[name] {
            // 会话正在建立：共享该打开任务，不另开通道；
            // 成败状态由 session(for:)/call 路径负责登记。
            _ = try? await pending.value
            return
        }
        if let existing = probeInFlight[name] {
            // 重叠 refresh：共享在飞的探测，结果由创建者提交。
            _ = await existing.value
            return
        }
        let task = Task<OnlineState, Never> { [self] in
            var outcome: OnlineState = .offline
            do {
                let channel = try await relay.openExec(machine: name)
                let session = MachineSession(channel: channel)
                do {
                    try await session.initialize(timeout: .seconds(5))
                    outcome = .online
                } catch {
                    outcome = .offline
                }
                await session.close()
            } catch {
                outcome = .offline
            }
            await commitProbe(name: name, outcome: outcome)
            return outcome
        }
        probeInFlight[name] = task
        _ = await task.value
    }

    /// 探测结果提交：仅当期间没有建立（或正在建立）会话时才写状态，
    /// 迟到的探测失败不得把已建立会话的机器改判离线；
    /// shutdown 后完成的探测不得复活已被清空的状态。
    private func commitProbe(name: String, outcome: OnlineState) {
        probeInFlight[name] = nil
        guard !stopped else { return }
        if sessions[name] == nil && opening[name] == nil {
            states[name] = outcome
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
        probeInFlight.removeAll()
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
