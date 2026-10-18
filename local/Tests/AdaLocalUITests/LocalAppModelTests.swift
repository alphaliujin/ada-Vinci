import XCTest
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

    func status() async -> RelayStatus { RelayStatus(state: .connected) }
    func machineStatuses() async -> [MachineStatus] { [] }
    func refreshMachines() async {}
    func forwardsSnapshot() async -> [ForwardStatus] { [] }
    func logs() -> [String] { [] }

    func addForward(_ cfg: ForwardConfig) async throws -> ForwardStatus {
        ForwardStatus(listenPort: cfg.listenPort, machine: cfg.machine,
                      dialAddr: cfg.dialAddr, activeConnections: 0)
    }

    func removeForward(port: UInt16) async throws {}
}
