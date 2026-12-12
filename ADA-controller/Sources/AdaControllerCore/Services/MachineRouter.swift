// MachineRouter.swift
// 自 AdaLocal（local/Sources/AdaLocalCore/MachineRouter.swift）原样复制，
// 仅调整文件头注释与模块归属；会话惰性建立、并发探测上限、重叠 refresh
// 去重与空闲会话回收的逻辑与 daemon 侧完全一致。
//
// 对外类型：OnlineState / MachineStatus（监控快照引用）与 MachineRouting
// （RelayMonitorService / MCPServer 的可注入协议）。

import Foundation
import AdaProtocol

public enum OnlineState: String, Sendable {
    case online, offline, unknown
}

public struct MachineStatus: Sendable, Equatable {
    /// relay 路由名/绑定键（重连、会话绑定用它），不一定适合直接展示。
    public var name: String
    /// 展示名：与 relay 仪表盘一致（identity，如「主机名（私网IP）」）；
    /// nil 表示没有更友好的名字，直接展示 name。
    public var displayName: String?
    public var state: OnlineState
    public var channels: Int

    public init(name: String, state: OnlineState, channels: Int,
                displayName: String? = nil) {
        self.name = name
        self.displayName = displayName
        self.state = state
        self.channels = channels
    }

    public var label: String { displayName ?? name }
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
    /// 跨 refresh 的全局在飞探测数：新开探测前必须占用槽位（上限
    /// maxProbeConcurrency），防止重叠 refresh 对不同机器集合产生 3k 个并发探测。
    private var activeProbes = 0
    /// 等待全局探测槽位的调用：槽位释放/shutdown 时按 FIFO 唤醒。
    private var probeSlotWaiters: [CheckedContinuation<Void, Never>] = []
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
        } catch is UnsentCallCancellation {
            throw CancellationError()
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
    /// probe() 另设全局在飞上限：跨重叠 refresh 的总探测数不超过
    /// maxProbeConcurrency，本窗口只会进一步收紧，不会放宽。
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
    /// 去重优先于占槽：已有会话记在线、共享 opening/probeInFlight 都不占槽；
    /// 只有必须新开探测时才申请全局槽位。槽位已满则挂起，醒来后重跑去重
    /// 检查——等待期间可能已建立会话或他人已开始探测本机。
    private func probe(machine name: String) async {
        while true {
            if let existing = sessions[name] {
                // 有会话不等于在线：先做一次轻量 ping 验活；失败则丢弃会话，
                // 继续走下面的探测以区分「离线」与「未知」。
                do {
                    try await existing.ping()
                    states[name] = .online
                    return
                } catch {
                    sessions.removeValue(forKey: name)
                    await existing.close()
                }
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
            if stopped { return }
            guard activeProbes < MachineRouter.maxProbeConcurrency else {
                await withCheckedContinuation { probeSlotWaiters.append($0) }
                continue
            }
            activeProbes += 1
            let task = Task<OnlineState, Never> { [self] in
                var outcome: OnlineState = .unknown
                do {
                    let channel = try await relay.openExec(machine: name)
                    let session = MachineSession(channel: channel)
                    do {
                        try await session.initialize(timeout: .seconds(5))
                        outcome = .online
                    } catch {
                        outcome = isUnknownMachine(error) ? .offline : .unknown
                    }
                    await session.close()
                } catch {
                    outcome = isUnknownMachine(error) ? .offline : .unknown
                }
                // Task<OnlineState, Never>：错误在体内全部消化，commitProbe
                // 必达——activeProbes 的递减恰好对应此处的一次递增。
                commitProbe(name: name, outcome: outcome)
                return outcome
            }
            probeInFlight[name] = task
            _ = await task.value
            return
        }
    }

    /// 探测结果提交：仅当期间没有建立（或正在建立）会话时才写状态，
    /// 迟到的探测失败不得把已建立会话的机器改判离线；
    /// shutdown 后完成的探测不得复活已被清空的状态。
    /// 同时释放全局槽位并唤醒一个等待者（先清 probeInFlight 再唤醒：
    /// 被唤醒者重查时不会误共享已提交的探测）。
    private func commitProbe(name: String, outcome: OnlineState) {
        probeInFlight[name] = nil
        activeProbes -= 1
        if !probeSlotWaiters.isEmpty {
            probeSlotWaiters.removeFirst().resume()
        }
        guard !stopped else { return }
        if sessions[name] == nil && opening[name] == nil {
            states[name] = outcome
        }
    }

    /// relay 以 CLOSE(0x0001) 明确拒绝 = 机器离线；其余失败（超时/断链/
    /// 协议错误）无法判定，保留「未知」。
    private func isUnknownMachine(_ error: Error) -> Bool {
        (error as? MachineSessionError) == .unknownMachine
    }

    /// 回收长期空闲会话只释放资源；在线状态保留，由下一次 refresh 的
    /// ping/探测刷新，避免把健康的在线机器误显示为「未知」。
    public func reapIdle() async {
        let now = ContinuousClock.now
        for (name, used) in lastUsed
        where (activeCalls[name] ?? 0) == 0 && now - used > idleTimeout {
            if let session = sessions.removeValue(forKey: name) { await session.close() }
            lastUsed.removeValue(forKey: name)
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
        // 唤醒全部槽位等待者：它们醒来后见到 stopped 直接返回，不再新开探测。
        // activeProbes 不在此清零：在飞探测的 commitProbe 仍需递减配平。
        let waiters = probeSlotWaiters
        probeSlotWaiters.removeAll()
        for continuation in waiters {
            continuation.resume()
        }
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
