// DirectMonitorServiceTests.swift
// 直连监控服务的契约测试。
//
// 覆盖：
// - 重叠刷新共享在途检查，全局并发不超过 3；
// - 超时/连接失败映射为离线；认证/密钥/平台问题映射为未知并暂停自动重试；
// - 删除后迟到的检查结果不落地；
// - stop() 结束状态流。

import Foundation
import XCTest
@testable import AdaControllerCore

final class DirectMonitorServiceTests: XCTestCase {

    // MARK: - 假实现

    actor Gate {
        private var permits = 0
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if permits > 0 {
                permits -= 1
                return
            }
            await withCheckedContinuation { waiters.append($0) }
        }

        func release(_ count: Int) {
            for _ in 0..<count {
                if waiters.isEmpty {
                    permits += 1
                } else {
                    waiters.removeFirst().resume()
                }
            }
        }
    }

    actor FakeChecker: DirectMachineChecking {
        private let results: [String: Result<DirectPlatform, Error>]
        private let gate: Gate?
        private(set) var invocations: [String] = []
        private(set) var active = 0
        private(set) var peak = 0

        init(results: [String: Result<DirectPlatform, Error>] = [:], gate: Gate? = nil) {
            self.results = results
            self.gate = gate
        }

        func check(_ machine: DirectMachine, password: String?) async throws -> DirectPlatform {
            invocations.append(machine.name)
            active += 1
            peak = max(peak, active)
            if let gate { await gate.wait() }
            active -= 1
            if let result = results[machine.name] { return try result.get() }
            return .linux
        }

        func snapshot() -> (invocations: [String], active: Int, peak: Int) {
            (invocations, active, peak)
        }
    }

    // MARK: - 支撑

    private func entry(_ index: Int) -> DirectMonitorService.Entry {
        DirectMonitorService.Entry(
            machine: DirectMachine(name: "m\(index)", host: "host-\(index)"),
            password: nil)
    }

    private func eventually(timeout: TimeInterval = 2,
                            _ condition: @Sendable () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    // MARK: - 用例

    func testManualRefreshSharesScheduledProbe() async throws {
        let entries = (0..<4).map(entry)
        let gate = Gate()
        let checker = FakeChecker(gate: gate)
        let service = DirectMonitorService(configuration: .init(entries: entries),
                                           checker: checker)
        await service.start()

        let threeStarted = await eventually {
            await checker.snapshot().invocations.count == 3
        }
        XCTAssertTrue(threeStarted, "周期检查应先启动 3 个探活")

        let manual = Task { await service.refreshNow() }
        try? await Task.sleep(for: .milliseconds(80))
        let whileBlocked = await checker.snapshot()
        XCTAssertEqual(whileBlocked.invocations.count, 3,
                       "重叠刷新必须共享在途探活，不能重复登录")

        await gate.release(3)
        let fourthStarted = await eventually {
            await checker.snapshot().invocations.count == 4
        }
        XCTAssertTrue(fourthStarted, "释放槽位后应开始第 4 台")
        await gate.release(1)
        await manual.value

        let final = await checker.snapshot()
        XCTAssertEqual(Set(final.invocations).count, 4, "每台机器只应被检查一次")
        XCTAssertLessThanOrEqual(final.peak, 3, "同时探活不得超过 3 台")
        await service.stop()
    }

    func testDeadlineAndFailureStates() async throws {
        let timeout = entry(0)
        let authentication = entry(1)
        let hostKey = entry(2)
        let healthy = entry(3)
        let checker = FakeChecker(results: [
            timeout.machine.name: .failure(DirectLoginError.timedOut),
            authentication.machine.name: .failure(DirectLoginError.authenticationFailed),
            hostKey.machine.name: .failure(DirectLoginError.hostKeyConflict),
            healthy.machine.name: .success(.linux),
        ])
        let service = DirectMonitorService(
            configuration: .init(entries: [timeout, authentication, hostKey, healthy]),
            checker: checker)

        await service.refreshNow()
        let states = await service.currentStatuses().map(\.state)
        XCTAssertEqual(states, [.offline, .unknown, .unknown, .online],
                       "超时/连接失败为离线；配置问题为未知")

        let firstCounts = await checker.snapshot().invocations
        await service.refreshNow()
        let secondCounts = await checker.snapshot().invocations
        XCTAssertEqual(secondCounts.filter { $0 == authentication.machine.name }.count, 1,
                       "认证异常应暂停自动重试")
        XCTAssertEqual(secondCounts.filter { $0 == hostKey.machine.name }.count, 1,
                       "主机密钥异常应暂停自动重试")
        XCTAssertEqual(firstCounts.count, 4)
    }

    func testDeleteDropsLateSnapshot() async throws {
        let target = entry(0)
        let gate = Gate()
        let checker = FakeChecker(gate: gate)
        let service = DirectMonitorService(
            configuration: .init(entries: [target]),
            checker: checker)

        let refresh = Task { await service.refreshNow() }
        let firstStarted = await eventually {
            await checker.snapshot().invocations.count == 1
        }
        XCTAssertTrue(firstStarted)
        await service.invalidate(id: target.machine.id)
        await gate.release(1)
        await refresh.value

        let statuses = await service.currentStatuses()
        XCTAssertTrue(statuses.isEmpty, "删除后迟到的结果不得复活机器")
    }

    /// 单台重连：清除暂停标记，只探活指定机器；其它机器不重复检查。
    func testRefreshOneClearsPauseAndProbesOnlyThatMachine() async throws {
        let auth = entry(0)
        let healthy = entry(1)
        let checker = FakeChecker(results: [
            auth.machine.name: .failure(DirectLoginError.authenticationFailed),
            healthy.machine.name: .success(.linux),
        ])
        let service = DirectMonitorService(
            configuration: .init(entries: [auth, healthy]), checker: checker)

        await service.refreshNow()
        await service.refreshNow()
        let pausedLoads = await checker.snapshot().invocations
        XCTAssertEqual(pausedLoads.filter { $0 == auth.machine.name }.count, 1,
                       "认证异常后全局刷新应跳过该机器")

        await service.refreshNow(id: auth.machine.id)
        let loads = await checker.snapshot().invocations
        XCTAssertEqual(loads.filter { $0 == auth.machine.name }.count, 2,
                       "单台重连应清除暂停并重新探活")
        XCTAssertEqual(loads.filter { $0 == healthy.machine.name }.count, 2,
                       "单台重连不应重复探活其它机器")
        await service.stop()
    }

    func testStopFinishesStream() async throws {
        let service = DirectMonitorService(configuration: .init(entries: [entry(0)]),
                                           checker: FakeChecker())
        let stream = service.snapshots()
        let finished = expectation(description: "stream finished")
        let consumer = Task {
            for await _ in stream {}
            finished.fulfill()
        }
        await service.start()
        await service.stop()
        await fulfillment(of: [finished], timeout: 2)
        consumer.cancel()
    }
}
