import XCTest
import Combine
@testable import AdaLocalUI
import AdaLocalCore

@MainActor
final class LocalAppModelTests: XCTestCase {
    func testRapidReloadsKeepExactlyOneLiveDaemonAndNoSpuriousError() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AdaLocalUI-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let configURL = directory.appendingPathComponent("config.json")
        try LocalConfigStore.save(
            LocalFileConfig(relayURL: "ws://127.0.0.1:9", clientToken: "test-token",
                            machines: [], forwards: []),
            to: configURL)

        let tracker = DaemonTracker()
        // 第一实例的 start 会被 gate 挂起，模拟"旧实例仍在启动中"的 reload 竞争。
        let gate = StartGate()
        let factory: @Sendable (LocalFileConfig, URL) -> any LocalDaemonRunning = { _, _ in
            let id = tracker.allocate()
            return FakeDaemon(id: id, tracker: tracker, gate: id == 1 ? gate : nil)
        }

        let model = LocalAppModel(configURL: configURL, daemonFactory: factory)

        try await waitUntil { tracker.startingIDs.contains(1) }
        XCTAssertEqual(tracker.liveIDs, [])

        // 两次快速 reload：此刻 stop() 对尚未 running 的第一实例是 no-op。
        model.reload()
        model.reload()
        await gate.release()

        // 只应剩下最后一代实例，且被取代的实例在启动完成后被真正 stop。
        try await waitUntil {
            tracker.createdCount >= 2
                && tracker.liveIDs == [tracker.lastCreatedID]
                && tracker.stoppedIDs.contains(1)
        }
        // 留出收尾窗口，确认没有迟到的实例把自己登记为运行中。
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(tracker.liveIDs, [tracker.lastCreatedID])
        XCTAssertTrue(tracker.stoppedIDs.contains(1))
        XCTAssertNil(model.runtimeError)
        XCTAssertNil(model.configError)
    }

    // MARK: - 刷新去重

    func testRefreshSkipsPublishingWhenDaemonStateUnchanged() async throws {
        let (model, daemon, directory) = try await makeModelWithFakeDaemon()
        defer { try? FileManager.default.removeItem(at: directory) }
        // 等到首次 refresh 已把 connected 状态发布出去，进入稳定态。
        try await waitUntil(timeout: .seconds(10)) { model.relayStatus.state == .connected }

        var emissions = 0
        let cancellable = model.objectWillChange.sink { _ in emissions += 1 }
        defer { cancellable.cancel() }

        let baseline = daemon.observedStatusCalls
        // 自动刷新循环每 500ms 一个 tick：再跑约 10 个 tick，期间 daemon 状态不变。
        try await waitUntil(timeout: .seconds(20)) {
            daemon.observedStatusCalls >= baseline + 10
        }
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertLessThanOrEqual(emissions, 2,
                                 "daemon 状态未变化时，刷新不应每个 tick 都发布 objectWillChange")
    }

    func testRefreshPublishesAndUpdatesWhenDaemonStateChanges() async throws {
        let (model, daemon, directory) = try await makeModelWithFakeDaemon()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await waitUntil(timeout: .seconds(10)) { model.relayStatus.state == .connected }

        var emissions = 0
        let cancellable = model.objectWillChange.sink { _ in emissions += 1 }
        defer { cancellable.cancel() }

        let baseline = daemon.observedStatusCalls
        daemon.setState(RelayStatus(state: .reconnecting, lastError: "probe failed"),
                        logs: ["relay: reconnecting"])

        try await waitUntil(timeout: .seconds(10)) {
            model.relayStatus.state == .reconnecting
                && model.logs == ["relay: reconnecting"]
                && daemon.observedStatusCalls > baseline
        }
        XCTAssertGreaterThanOrEqual(emissions, 1)
        XCTAssertEqual(model.relayStatus.lastError, "probe failed")
    }

    private func makeModelWithFakeDaemon() async throws
        -> (model: LocalAppModel, daemon: FakeDaemon, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AdaLocalUI-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let configURL = directory.appendingPathComponent("config.json")
        try LocalConfigStore.save(
            LocalFileConfig(relayURL: "ws://127.0.0.1:9", clientToken: "test-token",
                            machines: [], forwards: []),
            to: configURL)

        let tracker = DaemonTracker()
        let daemon = FakeDaemon(id: tracker.allocate(), tracker: tracker, gate: nil)
        let factory: @Sendable (LocalFileConfig, URL) -> any LocalDaemonRunning = { _, _ in daemon }
        let model = LocalAppModel(configURL: configURL, daemonFactory: factory)
        try await waitUntil(timeout: .seconds(10)) { tracker.liveIDs.contains(daemon.id) }
        return (model, daemon, directory)
    }

    private func waitUntil(timeout: Duration = .seconds(5),
                           _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("条件在 \(timeout) 内未满足")
        throw CancellationError()
    }
}

// MARK: - 测试替身

private final class DaemonTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var ids = 0
    private var created: [Int] = []
    private var starting: Set<Int> = []
    private var live: Set<Int> = []
    private var stopped: Set<Int> = []

    func allocate() -> Int {
        lock.lock(); defer { lock.unlock() }
        ids += 1
        created.append(ids)
        return ids
    }

    func markStarting(_ id: Int) {
        lock.lock(); starting.insert(id); lock.unlock()
    }

    func markStarted(_ id: Int) {
        lock.lock(); starting.remove(id); live.insert(id); lock.unlock()
    }

    func markStopped(_ id: Int) {
        lock.lock(); starting.remove(id); live.remove(id); stopped.insert(id); lock.unlock()
    }

    var createdCount: Int { lock.lock(); defer { lock.unlock() }; return created.count }
    var lastCreatedID: Int { lock.lock(); defer { lock.unlock() }; return created.last ?? 0 }
    var startingIDs: Set<Int> { lock.lock(); defer { lock.unlock() }; return starting }
    var liveIDs: Set<Int> { lock.lock(); defer { lock.unlock() }; return live }
    var stoppedIDs: Set<Int> { lock.lock(); defer { lock.unlock() }; return stopped }
}

/// 让第一实例的 start 精确停在测试控制点。
private actor StartGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if released { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        released = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

private final class FakeDaemon: LocalDaemonRunning, @unchecked Sendable {
    let id: Int
    private let tracker: DaemonTracker
    private let gate: StartGate?
    /// 刷新去重测试需要可变的 daemon 状态与轮询计数。
    private let stateLock = NSLock()
    private var currentStatus = RelayStatus(state: .connected)
    private var currentLogs: [String] = []
    private var statusCalls = 0

    init(id: Int, tracker: DaemonTracker, gate: StartGate?) {
        self.id = id
        self.tracker = tracker
        self.gate = gate
    }

    func start() async throws {
        tracker.markStarting(id)
        if let gate { await gate.wait() }
        tracker.markStarted(id)
    }

    func stop() async { tracker.markStopped(id) }

    func status() async -> RelayStatus {
        stateLock.lock(); defer { stateLock.unlock() }
        statusCalls += 1
        return currentStatus
    }

    /// 每次 refresh 会恰好调用一次 status()，可作为 tick 计数。
    var observedStatusCalls: Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return statusCalls
    }

    func setState(_ status: RelayStatus, logs: [String]) {
        stateLock.lock()
        currentStatus = status
        currentLogs = logs
        stateLock.unlock()
    }

    func machineStatuses() async -> [MachineStatus] { [] }
    func refreshMachines() async {}
    func forwardsSnapshot() async -> [ForwardStatus] { [] }

    func logs() -> [String] {
        stateLock.lock(); defer { stateLock.unlock() }
        return currentLogs
    }

    func addForward(_ cfg: ForwardConfig) async throws -> ForwardStatus {
        ForwardStatus(listenPort: cfg.listenPort, machine: cfg.machine,
                      dialAddr: cfg.dialAddr, activeConnections: 0)
    }

    func removeForward(port: UInt16) async throws {}
}
