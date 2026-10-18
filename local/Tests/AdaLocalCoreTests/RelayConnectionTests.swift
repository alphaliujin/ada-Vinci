import XCTest
@testable import AdaLocalCore
import AdaProtocol
import AdaTransport

final class RelayConnectionTests: XCTestCase {
    private func makeConnection(_ transport: PipeTransport) -> RelayConnection {
        RelayConnection(
            relayURL: URL(string: "https://relay.test")!, token: "tok",
            dialer: { _, _ in transport }, statusProbe: { _, _ in nil },
            registerTimeout: .seconds(2), backoffBase: .milliseconds(20),
            backoffMax: .milliseconds(20), backoffJitter: 0)
    }

    /// 启动 relay.run()，并让脚本化 relay 应答 register；返回 run 任务。
    private func start(_ conn: RelayConnection, relay: ScriptedRelay) async -> Task<Void, Never> {
        let registered = expectation(description: "registered")
        Task {
            guard let reg = await relay.nextRegister() else {
                XCTFail("未收到 register")
                registered.fulfill()
                return
            }
            XCTAssertEqual(reg.role, "client")
            try? await relay.sendRegistered()
            registered.fulfill()
        }
        let runTask = Task { await conn.run() }
        await fulfillment(of: [registered], timeout: 3)
        return runTask
    }

    func testConnectsAndOpensExec() async throws {
        let (clientTr, relayTr) = await PipeTransport.pair()
        let relay = ScriptedRelay(transport: relayTr)
        let conn = makeConnection(clientTr)
        let runTask = await start(conn, relay: relay)
        defer { Task { await conn.stop() }; runTask.cancel() }

        _ = try await conn.openExec(machine: "mac-mini")
        let open = try await relay.nextOpen()
        XCTAssertEqual(open?.type, .exec)
        XCTAssertEqual(open?.target, "mac-mini")
        let status = await conn.status()
        XCTAssertEqual(status.state, .connected)
    }

    func testConnectsAndOpensForward() async throws {
        let (clientTr, relayTr) = await PipeTransport.pair()
        let relay = ScriptedRelay(transport: relayTr)
        let conn = makeConnection(clientTr)
        let runTask = await start(conn, relay: relay)
        defer { Task { await conn.stop() }; runTask.cancel() }

        _ = try await conn.openForward(machine: "mac-mini", dialAddr: "127.0.0.1:3000")
        let open = try await relay.nextOpen()
        XCTAssertEqual(open?.type, .tcpForward)
        XCTAssertEqual(open?.target, "mac-mini")
        XCTAssertEqual(open?.dialAddr, "127.0.0.1:3000")
        let status = await conn.status()
        XCTAssertEqual(status.state, .connected)
    }

    func testOpenExecFailsFastAfterStop() async {
        let conn = RelayConnection(relayURL: URL(string: "https://relay.test")!, token: "tok")
        await conn.stop()

        let clock = ContinuousClock()
        let start = clock.now
        do {
            _ = try await conn.openExec(machine: "mac-mini")
            XCTFail("stopped 状态不应打开通道")
        } catch {
            XCTAssertEqual(error as? RelayConnectionError, .notConnected)
        }
        XCTAssertLessThan(clock.now - start, .seconds(1))
    }

    func testWaitConnectedObservesCancellation() async {
        // 拨号器一直不返回：run 停留在 .connecting，openExec 进入等待循环。
        let conn = RelayConnection(
            relayURL: URL(string: "https://relay.test")!, token: "tok",
            dialer: { _, _ in
                try await Task.sleep(for: .seconds(60))
                throw TransportError.closed
            },
            statusProbe: { _, _ in nil },
            registerTimeout: .seconds(1), backoffBase: .milliseconds(10),
            backoffMax: .milliseconds(10), backoffJitter: 0)
        let runTask = Task { await conn.run() }
        var state = await conn.status().state
        let stateDeadline = ContinuousClock.now + .seconds(2)
        while state != .connecting, ContinuousClock.now < stateDeadline {
            try? await Task.sleep(for: .milliseconds(10))
            state = await conn.status().state
        }
        XCTAssertEqual(state, .connecting)
        let openTask = Task { try await conn.openExec(machine: "mac-mini") }
        try? await Task.sleep(for: .milliseconds(100))

        let clock = ContinuousClock()
        let start = clock.now
        openTask.cancel()
        do {
            _ = try await openTask.value
            XCTFail("取消的 openExec 应抛错")
        } catch is CancellationError {
            // 期望路径：取消穿透 waitConnected。
        } catch {
            XCTFail("期望 CancellationError，实际 \(error)")
        }
        XCTAssertLessThan(clock.now - start, .seconds(1))

        await conn.stop()
        runTask.cancel()
        _ = await runTask.value
    }

    func testFatalAuthStops() async {
        let conn = RelayConnection(
            relayURL: URL(string: "https://relay.test")!, token: "bad",
            dialer: { _, _ in throw TransportError.closed },
            statusProbe: { _, _ in 401 },
            registerTimeout: .seconds(1), backoffBase: .milliseconds(10),
            backoffMax: .milliseconds(10), backoffJitter: 0)
        await conn.run()
        let status = await conn.status()
        XCTAssertEqual(status.state, .failed)
        XCTAssertTrue(status.lastError?.contains("401") == true)
    }
}
