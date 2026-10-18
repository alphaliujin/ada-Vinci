import Foundation
import AppKit
import Combine
import AdaLocalCore

@MainActor
public final class LocalAppModel: ObservableObject {
    @Published public private(set) var relayStatus = RelayStatus(state: .stopped)
    @Published public private(set) var machines: [MachineStatus] = []
    @Published public private(set) var forwards: [ForwardStatus] = []
    @Published public private(set) var logs: [String] = []
    @Published public private(set) var configError: String?
    @Published public private(set) var runtimeError: String?

    private var daemon: LocalDaemon?
    private var refreshTask: Task<Void, Never>?
    private let configURL: URL

    public init(configURL: URL = LocalPaths.configURL) {
        self.configURL = configURL
        startRefreshLoop()
        startDaemon()
    }

    public func startDaemon() {
        // 先停旧 daemon，再起新的：两者共用同一组监听端口与 socket 路径，
        // 若 stop 与 start 并发，新 daemon 会因端口仍被旧实例占用而启动失败。
        let stopping = stopDaemon()
        Task {
            await stopping?.value
            do {
                let config = try LocalConfigStore.load(from: configURL)
                configError = nil
                runtimeError = nil
                let daemon = LocalDaemon(config: config, configURL: configURL)
                self.daemon = daemon
                do {
                    try await daemon.start()
                } catch {
                    runtimeError = "daemon 启动失败: \(error)"
                }
            } catch let error as LocalConfigError {
                configError = error.message
                runtimeError = nil
                relayStatus = RelayStatus(state: .stopped)
                machines = []; forwards = []; logs = []
            } catch {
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
            machines = await daemon.machineStatuses()
            await daemon.refreshMachines()
            machines = await daemon.machineStatuses()
        }
    }

    public func addForward(localPort: String, target: String) {
        guard let daemon else { return }
        do {
            let cfg = try ForwardSpec.parse(localPort: localPort, target: target)
            Task {
                do { _ = try await daemon.addForward(cfg); forwards = await daemon.forwardsSnapshot() }
                catch { runtimeError = "添加转发失败: \(error)" }
            }
        } catch { runtimeError = "转发参数错误" }
    }

    public func removeForward(port: UInt16) {
        guard let daemon else { return }
        Task {
            do { try await daemon.removeForward(port: port); forwards = await daemon.forwardsSnapshot() }
            catch { runtimeError = "移除转发失败: \(error)" }
        }
    }

    public func quit() {
        _ = stopDaemon()
        NSApplication.shared.terminate(nil)
    }

    private func stopDaemon() -> Task<Void, Never>? {
        guard let daemon else { return nil }
        self.daemon = nil
        return Task { await daemon.stop() }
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
        relayStatus = await daemon.status()
        machines = await daemon.machineStatuses()
        forwards = await daemon.forwardsSnapshot()
        logs = daemon.logs()
    }
}
