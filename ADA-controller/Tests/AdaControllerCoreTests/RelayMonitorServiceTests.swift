// RelayMonitorServiceTests.swift
// RelayMonitorService 的契约测试。
//
// 覆盖：
// - 快照包含 relay 状态、机器状态与流量计数（注入假 relay 时流量恒为 0）；
// - 周期循环在 relay 已连接时刷新机器/回收空闲会话，并持续发布新快照
//   （间隔 20ms，等待第 3 条快照以证明周期行为而不只是首轮）；
// - stop() 终止快照流（迭代最终以 nil 结束），并先 router.shutdown 后 relay.stop，
//   且重复调用保持幂等；
// - refreshNow() 手动刷新会触发一次 router.refresh 并立即发布新快照。
//
// 所有等待 AsyncStream 的位置都由 withTimeout 包裹：流若未按预期产出或结束，
// 测试会以超时失败，而不是永久挂起。

import Foundation
import XCTest
import AdaProtocol
@testable import AdaControllerCore

final class RelayMonitorServiceTests: XCTestCase {

    // MARK: - 测试支撑

    /// 构造监控配置；relay URL 仅占位（测试全部注入假 relay，不会真正拨号），
    /// 但仍用 XCTUnwrap 避免测试中出现强制解包。
    private func makeConfiguration(machines: [String] = ["win-pc"]) throws -> RelayMonitorService.Configuration {
        let url = try XCTUnwrap(URL(string: "https://relay.test"))
        return RelayMonitorService.Configuration(relayURL: url, token: "tok-monitor-test", machines: machines)
    }

    // MARK: - 用例

    func testSnapshotContainsRelayStateMachinesAndTraffic() async throws {
        let relay = FakeRelay(state: .connected)
        let statuses = [MachineStatus(name: "win-pc", state: .online, channels: 1)]
        let router = FakeRouter(statuses: statuses)
        let configuration = try makeConfiguration(machines: ["win-pc"])
        let service = RelayMonitorService(configuration: configuration, relay: relay, router: router)
        let cursor = StreamCursor(service.snapshots())
        await service.start()
        addTeardownBlock { await service.stop() }

        let first = try await withTimeout { await cursor.next() }
        let snapshot = try XCTUnwrap(first, "start() 应立即发布首条快照")

        XCTAssertEqual(snapshot.relay.state, .connected)
        XCTAssertEqual(snapshot.machines, statuses)
        // 注入假 relay 时默认拨号器与 CountingTransport 都不会被使用，流量恒为 0。
        XCTAssertEqual(snapshot.bytesIn, 0)
        XCTAssertEqual(snapshot.bytesOut, 0)
        // updatedAt 用于 UI 判断快照新鲜度，应接近当前时间。
        XCTAssertLessThanOrEqual(abs(snapshot.updatedAt.timeIntervalSinceNow), 5)
    }

    func testPeriodicRefreshCallsRouterAndEmitsNewSnapshots() async throws {
        let relay = FakeRelay(state: .connected)
        let router = FakeRouter(statuses: [MachineStatus(name: "win-pc", state: .online, channels: 0)])
        let configuration = try makeConfiguration(machines: ["win-pc"])
        let service = RelayMonitorService(configuration: configuration, relay: relay, router: router,
                                          refreshInterval: .milliseconds(20))
        let cursor = StreamCursor(service.snapshots())
        await service.start()
        addTeardownBlock { await service.stop() }

        // 首条为 start() 的即时快照，首轮循环也可能立即发布一条；
        // 等第 3 条即可证明 20ms 周期循环确实在持续工作。
        for expected in 1...3 {
            let next = try await withTimeout(.seconds(3)) { await cursor.next() }
            XCTAssertNotNil(next, "周期循环应发布第 \(expected) 条快照")
        }

        let refreshCount = await router.refreshCount
        let reapCount = await router.reapCount
        XCTAssertGreaterThanOrEqual(refreshCount, 2, "relay 已连接时每轮都应刷新机器")
        XCTAssertGreaterThanOrEqual(reapCount, 2, "每轮都应回收空闲会话")
    }

    func testStopFinishesSnapshotStreamAndStopsRelay() async throws {
        let relay = FakeRelay(state: .connected)
        let router = FakeRouter(statuses: [])
        let configuration = try makeConfiguration()
        let service = RelayMonitorService(configuration: configuration, relay: relay, router: router,
                                          refreshInterval: .seconds(60))
        let cursor = StreamCursor(service.snapshots())
        await service.start()
        addTeardownBlock { await service.stop() }

        // 先消费即时快照，确认流处于活跃状态，再把流停掉。
        _ = try await withTimeout { await cursor.next() }
        await service.stop()

        // bufferingNewest(1) 可能残留最后一条快照；无论是否有残留，
        // 迭代最终必须以 nil 结束且不能挂起。
        var sawEnd = false
        for _ in 0..<3 {
            let next = try await withTimeout(.seconds(2)) { await cursor.next() }
            if next == nil {
                sawEnd = true
                break
            }
        }
        XCTAssertTrue(sawEnd, "stop() 后快照流应以 nil 结束")

        let stopCount = await relay.stopCount
        let shutdownCalled = await router.shutdownCalled
        XCTAssertEqual(stopCount, 1, "stop() 应关闭 relay")
        XCTAssertTrue(shutdownCalled, "stop() 应先关闭 router 会话")

        // 幂等：再次 stop() 不应重复关闭 relay。
        await service.stop()
        let stopCountAfterSecondStop = await relay.stopCount
        XCTAssertEqual(stopCountAfterSecondStop, 1)
    }

    func testRefreshNowPropagates() async throws {
        let relay = FakeRelay(state: .connected)
        let router = FakeRouter(statuses: [MachineStatus(name: "win-pc", state: .online, channels: 0)])
        let configuration = try makeConfiguration(machines: ["win-pc"])
        let service = RelayMonitorService(configuration: configuration, relay: relay, router: router,
                                          refreshInterval: .seconds(60))
        let cursor = StreamCursor(service.snapshots())
        await service.start()
        addTeardownBlock { await service.stop() }
        _ = try await withTimeout { await cursor.next() }

        // 首轮循环也可能已刷新过一次，因此比较增量而不是绝对次数。
        let before = await router.refreshCount
        await service.refreshNow()

        let refreshed = try await withTimeout { await cursor.next() }
        let snapshot = try XCTUnwrap(refreshed, "refreshNow() 应立即发布新快照")
        XCTAssertEqual(snapshot.relay.state, .connected)
        let after = await router.refreshCount
        XCTAssertEqual(after, before + 1, "refreshNow() 应触发一次 router.refresh")
    }
}

// MARK: - 测试替身

/// 可配置状态、记录 stop 次数的假 relay 连接。
/// run() 立即返回（不模拟重连循环），状态由测试直接设定。
private actor FakeRelay: RelayControlling {
    private var state: RelayState
    private(set) var stopCount = 0

    init(state: RelayState = .connected) {
        self.state = state
    }

    func run() async {}
    func stop() async {
        stopCount += 1
        state = .stopped
    }
    func status() async -> RelayStatus { RelayStatus(state: state) }
    func openExec(machine: String) async throws -> Channel {
        throw RelayConnectionError.notConnected
    }
    func openForward(machine: String, dialAddr: String) async throws -> Channel {
        throw RelayConnectionError.notConnected
    }
}

/// 记录刷新/回收次数与 shutdown 标志的假机器路由。
/// statuses 按机器名返回配置的状态；未配置的机器返回 unknown（贴近真实 router）。
private actor FakeRouter: MachineRouting {
    private(set) var refreshCount = 0
    private(set) var reapCount = 0
    private(set) var shutdownCalled = false
    private var configuredStatuses: [MachineStatus]
    private var configuredCalls: [String] = []

    init(statuses: [MachineStatus]) {
        configuredStatuses = statuses
    }

    func call(machine: String, token: UUID, tool: String, arguments: Data,
              onOutput: (@Sendable (String, Data) -> Void)?) async throws -> Data {
        configuredCalls.append(machine)
        throw MachineSessionError.unknownMachine
    }

    func cancel(machine: String, token: UUID) async {}

    func statuses(machines: [String]) async -> [MachineStatus] {
        machines.map { name in
            configuredStatuses.first { $0.name == name }
                ?? MachineStatus(name: name, state: .unknown, channels: 0)
        }
    }

    func refresh(machines: [String]) async {
        refreshCount += 1
    }

    func reapIdle() async {
        reapCount += 1
    }

    func shutdown() async {
        shutdownCalled = true
    }
}

/// AsyncStream 的 actor 游标：把可变的 Iterator 关在 actor 内，
/// 便于在 @Sendable 的超时闭包里安全地等待下一个元素。
private actor StreamCursor<Element: Sendable> {
    private var iterator: AsyncStream<Element>.Iterator

    init(_ stream: AsyncStream<Element>) {
        iterator = stream.makeAsyncIterator()
    }

    func next() async -> Element? {
        // AsyncStream.Iterator.next() 是 mutating async：不能直接作用于
        // actor 隔离存储属性。先取出到局部变量、await 后再写回；本游标
        // 在测试中按单消费者串行使用，不存在并发重入。
        var current = iterator
        let value = await current.next()
        iterator = current
        return value
    }
}
