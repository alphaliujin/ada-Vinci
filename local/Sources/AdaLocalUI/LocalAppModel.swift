import Foundation
import AppKit
import Combine
import AdaLocalCore

/// LocalAppModel 依赖的 daemon 能力。生产实现是 `LocalDaemon`；
/// 测试可注入轻量替身，验证 reload 的代际与实例身份语义。
public protocol LocalDaemonRunning: AnyObject, Sendable {
    func start() async throws
    func stop() async
    func status() async -> RelayStatus
    func machineStatuses() async -> [MachineStatus]
    func refreshMachines() async
    func forwardsSnapshot() async -> [ForwardStatus]
    func logs() -> [String]
    func addForward(_ cfg: ForwardConfig) async throws -> ForwardStatus
    func removeForward(port: UInt16) async throws
}

extension LocalDaemon: LocalDaemonRunning {}

@MainActor
public final class LocalAppModel: ObservableObject {
    @Published public private(set) var relayStatus = RelayStatus(state: .stopped)
    @Published public private(set) var machines: [MachineStatus] = []
    @Published public private(set) var forwards: [ForwardStatus] = []
    @Published public private(set) var logs: [String] = []
    @Published public private(set) var configError: String?
    @Published public private(set) var runtimeError: String?

    private var daemon: (any LocalDaemonRunning)?
    /// 生命周期代际：每次 start/reload/stop 递增。过期代际的任务不得发布状态或错误。
    private var generation = 0
    /// 串行化 start/stop：`LocalDaemon.stop()` 在 start 完成前是 no-op，
    /// 新一代必须等上一代生命周期任务（含过期实例自停）收尾。
    private var lifecycleTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private let configURL: URL
    private let daemonFactory: @Sendable (LocalFileConfig, URL) -> any LocalDaemonRunning

    public init(configURL: URL = LocalPaths.configURL,
                daemonFactory: @escaping @Sendable (LocalFileConfig, URL) -> any LocalDaemonRunning = {
                    LocalDaemon(config: $0, configURL: $1)
                }) {
        self.configURL = configURL
        self.daemonFactory = daemonFactory
        startRefreshLoop()
        startDaemon()
    }

    public func startDaemon() {
        generation += 1
        let gen = generation
        let old = daemon
        daemon = nil
        let previous = lifecycleTask
        lifecycleTask = Task {
            // 旧实例可能仍在 start() 中（此时 stop 是 no-op）：等上一代任务
            // 收尾后再启动新实例，避免两者争抢同一组端口与 socket 路径。
            await previous?.value
            await old?.stop()
            guard gen == self.generation else { return }
            do {
                let config = try LocalConfigStore.load(from: configURL)
                guard gen == self.generation else { return }
                configError = nil
                runtimeError = nil
                let daemon = daemonFactory(config, configURL)
                self.daemon = daemon
                do {
                    try await daemon.start()
                    // 启动期间可能已被更新的一代取代：必须自行停止，
                    // 否则会留下一个无人持有的运行中 daemon。
                    if gen != self.generation || self.daemon !== daemon {
                        await daemon.stop()
                    }
                } catch {
                    guard gen == self.generation, self.daemon === daemon else { return }
                    runtimeError = "daemon 启动失败: \(error)"
                }
            } catch let error as LocalConfigError {
                guard gen == self.generation else { return }
                configError = error.message
                runtimeError = nil
                relayStatus = RelayStatus(state: .stopped)
                machines = []; forwards = []; logs = []
            } catch {
                guard gen == self.generation else { return }
                configError = "配置错误（\(configURL.path)）: \(error.localizedDescription)"
                runtimeError = nil
                relayStatus = RelayStatus(state: .stopped)
                machines = []; forwards = []; logs = []
            }
        }
    }

    public func reload() { startDaemon() }

    public func refreshMachines() {
        guard let daemon else { return }
        Task {
            let statuses = await daemon.machineStatuses()
            guard self.daemon === daemon else { return }
            machines = statuses
            await daemon.refreshMachines()
            guard self.daemon === daemon else { return }
            let refreshed = await daemon.machineStatuses()
            guard self.daemon === daemon else { return }
            machines = refreshed
        }
    }

    public func addForward(localPort: String, target: String) {
        guard let daemon else { return }
        do {
            let cfg = try ForwardSpec.parse(localPort: localPort, target: target)
            Task {
                do {
                    _ = try await daemon.addForward(cfg)
                    guard self.daemon === daemon else { return }
                    let snapshot = await daemon.forwardsSnapshot()
                    guard self.daemon === daemon else { return }
                    forwards = snapshot
                } catch {
                    guard self.daemon === daemon else { return }
                    runtimeError = "添加转发失败: \(error)"
                }
            }
        } catch { runtimeError = "转发参数错误" }
    }

    public func removeForward(port: UInt16) {
        guard let daemon else { return }
        Task {
            do {
                try await daemon.removeForward(port: port)
                guard self.daemon === daemon else { return }
                let snapshot = await daemon.forwardsSnapshot()
                guard self.daemon === daemon else { return }
                forwards = snapshot
            } catch {
                guard self.daemon === daemon else { return }
                runtimeError = "移除转发失败: \(error)"
            }
        }
    }

    public func quit() {
        _ = stopDaemon()
        NSApplication.shared.terminate(nil)
    }

    private func stopDaemon() -> Task<Void, Never>? {
        generation += 1
        let old = daemon
        daemon = nil
        let previous = lifecycleTask
        lifecycleTask = nil
        guard old != nil || previous != nil else { return nil }
        let task = Task {
            await previous?.value
            await old?.stop()
        }
        lifecycleTask = task
        return task
    }

    private func startRefreshLoop() {
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func refresh() async {
        guard let daemon else { return }
        let status = await daemon.status()
        guard self.daemon === daemon else { return }
        // 500ms 轮询下状态通常不变：仅在值变化时写 @Published，
        // 避免每 tick 都触发 SwiftUI 菜单栏重绘。
        if status != relayStatus { relayStatus = status }
        let machines = await daemon.machineStatuses()
        guard self.daemon === daemon else { return }
        if machines != self.machines { self.machines = machines }
        let forwards = await daemon.forwardsSnapshot()
        guard self.daemon === daemon else { return }
        if forwards != self.forwards { self.forwards = forwards }
        let logs = daemon.logs()
        guard self.daemon === daemon else { return }
        if logs != self.logs { self.logs = logs }
    }
}
