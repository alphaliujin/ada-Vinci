// DirectMonitorService.swift
// 直连机器的周期性状态检查：完全独立于 relay 监控。
//
// 约定：
// - 只检查配置中仍存在且未被认证异常暂停的机器；
// - 同一机器共享在途检查，重叠刷新不会产生重复登录尝试；
// - 全局最多 3 个检查在飞；每台由注入的 checker 自行施加 20 秒超时；
// - stop() 终止流；invalidate(id:) 使删除后的迟到结果无法落地。

import Foundation
import os

private let directMonitorLog = Logger(subsystem: "com.ada-vinci.ADA-controller",
                                     category: "direct-monitor")

/// 后台检查能力（不含首次信任流程）。
public protocol DirectMachineChecking: Sendable {
    func check(_ machine: DirectMachine, password: String?) async throws -> DirectPlatform
}

/// 直连监控服务。
public actor DirectMonitorService {
    /// 一台待检查机器（密码来自 Keychain，只在内存中使用）。
    public struct Entry: Sendable, Equatable {
        public var machine: DirectMachine
        public var password: String?

        public init(machine: DirectMachine, password: String?) {
            self.machine = machine
            self.password = password
        }
    }

    public struct Configuration: Sendable {
        public var entries: [Entry]
        public var interval: Duration

        public init(entries: [Entry], interval: Duration = .seconds(15)) {
            self.entries = entries
            self.interval = interval
        }
    }

    private let checker: any DirectMachineChecking
    private let interval: Duration
    private let maxConcurrentProbes: Int
    private let sleeper: @Sendable (Duration) async -> Void

    private var entries: [Entry]
    private var statuses: [UUID: MachineStatus] = [:]
    /// 认证/密钥/平台等配置问题：暂停自动重试，直到服务重建。
    private var paused: Set<UUID> = []
    private var inFlight: [UUID: Task<(MachineStatus, Bool), Never>] = [:]
    private var activeProbes = 0
    private var slotWaiters: [CheckedContinuation<Void, Never>] = []
    private var stopped = false
    private var running = false
    private var loopTask: Task<Void, Never>?

    private let stream: AsyncStream<[MachineStatus]>
    private let continuation: AsyncStream<[MachineStatus]>.Continuation

    public init(configuration: Configuration,
                checker: any DirectMachineChecking,
                maxConcurrentProbes: Int = 3,
                sleeper: @escaping @Sendable (Duration) async -> Void = {
                    try? await Task.sleep(for: $0)
                }) {
        self.entries = configuration.entries
        self.interval = configuration.interval
        self.checker = checker
        self.maxConcurrentProbes = max(1, maxConcurrentProbes)
        self.sleeper = sleeper
        let (stream, continuation) = AsyncStream<[MachineStatus]>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        self.stream = stream
        self.continuation = continuation
    }

    /// 状态流；晚订阅者立即拿到最近一次快照。
    public nonisolated func snapshots() -> AsyncStream<[MachineStatus]> {
        stream
    }

    /// 启动周期检查（幂等）。
    public func start() async {
        guard !running, !stopped else { return }
        running = true
        publish()
        let interval = self.interval
        let sleeper = self.sleeper
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshNow()
                await sleeper(interval)
            }
        }
    }

    /// 立即刷新全部未暂停机器（与周期循环共享在途检查）。
    public func refreshNow() async {
        guard !stopped else { return }
        let targets = entries.filter { !paused.contains($0.machine.id) }.map(\.machine.id)
        await withTaskGroup(of: Void.self) { group in
            var remaining = targets[...]
            var inGroup = 0
            while inGroup < maxConcurrentProbes, let id = remaining.popFirst() {
                inGroup += 1
                group.addTask { _ = await self.probe(id) }
            }
            while await group.next() != nil {
                inGroup -= 1
                if let id = remaining.popFirst() {
                    inGroup += 1
                    group.addTask { _ = await self.probe(id) }
                }
            }
        }
        publish()
    }

    /// 立即重试一台机器：清除暂停标记后单独探活（用户手动「重连」）。
    /// 机器不存在或服务已停止时是安全空操作。
    public func refreshNow(id: UUID) async {
        guard !stopped, entries.contains(where: { $0.machine.id == id }) else { return }
        paused.remove(id)
        _ = await probe(id)
        publish()
    }

    /// 当前状态（按配置顺序；尚未检查过的为 unknown）。
    public func currentStatuses() -> [MachineStatus] {
        entries.map { entry in
            statuses[entry.machine.id]
                ?? MachineStatus(name: entry.machine.name, state: .unknown, channels: 0)
        }
    }

    /// 删除一台机器：丢弃其状态并阻止迟到的检查结果落地。
    public func invalidate(id: UUID) {
        entries.removeAll { $0.machine.id == id }
        statuses.removeValue(forKey: id)
        paused.remove(id)
        inFlight[id]?.cancel()
        inFlight.removeValue(forKey: id)
        publish()
    }

    /// 停止周期检查并结束状态流（幂等）。
    public func stop() async {
        guard !stopped else { return }
        stopped = true
        running = false
        loopTask?.cancel()
        loopTask = nil
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
        let waiters = slotWaiters
        slotWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        continuation.finish()
    }

    // MARK: - 内部

    private func probe(_ id: UUID) async -> MachineStatus? {
        if let task = inFlight[id] {
            return (await task.value).0
        }
        guard !stopped, !paused.contains(id),
              let entry = entries.first(where: { $0.machine.id == id }) else {
            return nil
        }
        await acquireSlot()
        // 等槽期间可能已被共享、删除或暂停。
        if let task = inFlight[id] {
            releaseSlot()
            return (await task.value).0
        }
        guard !stopped, !paused.contains(id),
              entries.contains(where: { $0.machine.id == id }) else {
            releaseSlot()
            return nil
        }

        let checker = self.checker
        let task = Task<(MachineStatus, Bool), Never> {
            let state: OnlineState
            var pause = false
            do {
                _ = try await checker.check(entry.machine, password: entry.password)
                state = .online
            } catch let failure {
                let reason = failure.localizedDescription
                switch failure as? DirectLoginError {
                case .timedOut?, .sshFailure?:
                    state = .offline
                    directMonitorLog.error(
                        "直连检查失败 \(entry.machine.name, privacy: .public)：\(reason, privacy: .public)")
                case .authenticationFailed?, .hostKeyConflict?, .unsupportedPlatform?,
                        .passwordRequired?, .fingerprintNotConfirmed?, .invalidMachine?:
                    state = .unknown
                    pause = true
                    directMonitorLog.error(
                        "直连检查暂停 \(entry.machine.name, privacy: .public)：\(reason, privacy: .public)")
                default:
                    state = .unknown
                    directMonitorLog.error(
                        "直连检查异常 \(entry.machine.name, privacy: .public)：\(reason, privacy: .public)")
                }
            }
            return (MachineStatus(name: entry.machine.name, state: state, channels: 0), pause)
        }
        inFlight[id] = task
        let (status, shouldPause) = await task.value
        inFlight[id] = nil
        releaseSlot()

        // 迟到的结果不得复活已删除/已停止的机器。
        if !stopped, entries.contains(where: { $0.machine.id == id }) {
            statuses[id] = status
            if shouldPause { paused.insert(id) }
            publish()
        }
        return status
    }

    private func acquireSlot() async {
        while activeProbes >= maxConcurrentProbes, !stopped {
            await withCheckedContinuation { slotWaiters.append($0) }
        }
        if !stopped { activeProbes += 1 }
    }

    private func releaseSlot() {
        activeProbes = max(0, activeProbes - 1)
        if !slotWaiters.isEmpty {
            slotWaiters.removeFirst().resume()
        }
    }

    private func publish() {
        continuation.yield(currentStatuses())
    }
}

