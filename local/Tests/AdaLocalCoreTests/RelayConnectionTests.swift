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
