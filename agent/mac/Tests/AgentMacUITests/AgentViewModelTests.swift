import XCTest
import AgentMac
@testable import AgentMacUI

/// 异步闸门：把 stop() 挂起，验证重载必须等旧实例停止后才启动新实例。
private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if open {
                lock.unlock()
                continuation.resume()
                return
            }
            waiter = continuation
            lock.unlock()
        }
    }

    func release() {
        lock.lock()
        open = true
        let pending = waiter
        waiter = nil
        lock.unlock()
        pending?.resume()
    }
}

/// 线程安全的有序事件/计数记录。
private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []

    func append(_ item: String) {
        lock.lock()
        items.append(item)
        lock.unlock()
    }

    var snapshot: [String] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

/// 可控 agent 替身：run() 记录启动并循环到 stop 置位；stop() 可被闸门挂起。
private final class FakeAgent: AgentRunning, @unchecked Sendable {
    private let name: String
    private let recorder: Recorder
    private let stopGate: AsyncGate?
    private let logQueue = LogQueue()
    private let lock = NSLock()
    private var stopped = false

    init(name: String, recorder: Recorder, stopGate: AsyncGate?) {
        self.name = name
        self.recorder = recorder
        self.stopGate = stopGate
    }

    var logs: LogQueue { logQueue }

    func run() async throws {
        recorder.append("run:\(name)")
        while true {
            lock.lock()
            let done = stopped
            lock.unlock()
            if done { break }
            try? await Task.sleep(for: .milliseconds(2))
        }
        recorder.append("runExit:\(name)")
    }

    func stop() async {
        recorder.append("stop:\(name)")
        if let stopGate { await stopGate.wait() }
        lock.lock()
        stopped = true
        lock.unlock()
    }

    func status() async -> AgentStatus {
        lock.lock()
        let done = stopped
        lock.unlock()
        return AgentStatus(state: done ? .stopped : .connected)
    }
}

@MainActor
final class AgentViewModelTests: XCTestCase {
    private func makeConfigFile(name: String = "mac-mini") throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-mac-vm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("config.json")
        let json = #"{"relayURL":"https://relay.example.com","token":"tok-123456","name":"\#(name)"}"#
        try Data(json.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }

    private func waitUntil(timeout: Duration = .seconds(2),
                           _ condition: @escaping @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// 重载必须先等旧实例停止，再创建新实例：否则两者会用同一个机器名争抢注册。
    func testReloadWaitsForOldAgentToStop() async throws {
        let configURL = try makeConfigFile()
        let recorder = Recorder()
        let created = Recorder()
        let gate = AsyncGate()
        let model = AgentViewModel(configURL: configURL) { cfg in
            let index = created.snapshot.count + 1
            created.append("create#\(index)")
            return FakeAgent(name: "\(cfg.name)#\(index)", recorder: recorder,
                             stopGate: index == 1 ? gate : nil)
        }

        let started = await waitUntil { recorder.snapshot.contains("run:mac-mini#1") }
        XCTAssertTrue(started, "首实例应启动: \(recorder.snapshot)")

        model.reload()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(created.snapshot.count, 1,
                       "旧实例未停止前不得创建新实例: \(recorder.snapshot)")
        XCTAssertTrue(recorder.snapshot.contains("stop:mac-mini#1"),
                      "重载应立即开始停止旧实例: \(recorder.snapshot)")
        XCTAssertFalse(recorder.snapshot.contains("run:mac-mini#2"))

        gate.release()
        let createdSecond = await waitUntil { created.snapshot.count == 2 }
        XCTAssertTrue(createdSecond, "旧实例停止后应创建新实例: \(recorder.snapshot)")
        let ranSecond = await waitUntil { recorder.snapshot.contains("run:mac-mini#2") }
        XCTAssertTrue(ranSecond, "新实例应启动: \(recorder.snapshot)")

        let events = recorder.snapshot
        let stopIndex = try XCTUnwrap(events.firstIndex(of: "stop:mac-mini#1"))
        let runIndex = try XCTUnwrap(events.firstIndex(of: "run:mac-mini#2"))
        XCTAssertLessThan(stopIndex, runIndex, "必须先停旧实例再起新实例: \(events)")
    }

    /// 重载进行中的重复点击必须被忽略，否则会排队出多个实例。
    func testRepeatedReloadIgnoredWhileReloading() async throws {
        let configURL = try makeConfigFile()
        let recorder = Recorder()
        let created = Recorder()
        let gate = AsyncGate()
        let model = AgentViewModel(configURL: configURL) { cfg in
            let index = created.snapshot.count + 1
            created.append("create#\(index)")
            return FakeAgent(name: "\(cfg.name)#\(index)", recorder: recorder,
                             stopGate: index == 1 ? gate : nil)
        }
        _ = await waitUntil { recorder.snapshot.contains("run:mac-mini#1") }

        model.reload()
        try await Task.sleep(for: .milliseconds(50))
        model.reload()
        gate.release()

        let finished = await waitUntil { created.snapshot.count >= 2 }
        XCTAssertTrue(finished, "重载应完成: \(created.snapshot)")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(created.snapshot.count, 2,
                       "重载期间的重复点击不得创建额外实例: \(created.snapshot)")
        XCTAssertFalse(model.isReloading)
    }
}
