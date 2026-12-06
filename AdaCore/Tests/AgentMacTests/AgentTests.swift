import XCTest
@testable import AdaProtocol
@testable import AdaTransport
@testable import AgentMac
import TestSupport

final class AgentTests: XCTestCase {
    func testConnectAttachDetachAndReconnect() async throws {
        let dialer = await ScriptedDialer.make(transports: 2)
        var options = AgentOptions()
        options.dialer = { url, headers in try await dialer.next(url, headers) }
        options.statusProbe = { _, _ in nil }
        options.registerTimeout = .seconds(1)
        options.keepaliveInterval = .seconds(30)
        options.keepaliveTimeout = .seconds(5)
        options.backoffBase = .milliseconds(20)
        options.backoffMax = .milliseconds(20)
        options.backoffJitter = 0

        let agent = Agent(config: AgentConfig(
            relayURL: URL(string: "https://relay.test")!, token: "tok", name: "mac-mini"),
            options: options)
        let task = Task { try await agent.run() }
        defer { task.cancel() }

        let first = await dialer.relay(0)
        _ = await first.nextEvent(timeout: .seconds(2))
        try await first.sendEvent(Data(#"{"type":"registered","protoVersion":1,"machineName":"mac-mini","attached":false}"#.utf8))
        try await first.sendEvent(Data(#"{"type":"attach","client":"c1","channels":1}"#.utf8))
        try await Task.sleep(for: .milliseconds(100))
        let s1 = await agent.status()
        XCTAssertEqual(s1.state, .connected)
        XCTAssertEqual(s1.attachedCount, 1)

        let logs = agent.logs.snapshot().map(\.text)
        XCTAssertTrue(logs.contains { $0.contains("已连接 relay") }, "应记录连接成功日志: \(logs)")

        let traffic = await agent.status()
        XCTAssertGreaterThan(traffic.bytesIn, 0, "注册/事件帧应计入下行流量")
        XCTAssertGreaterThan(traffic.bytesOut, 0, "register 帧应计入上行流量")

        await first.close()
        let second = await dialer.relay(1)
        _ = await second.nextEvent(timeout: .seconds(2))
        try await second.sendEvent(Data(#"{"type":"registered","protoVersion":1,"machineName":"mac-mini","attached":true}"#.utf8))
        try await Task.sleep(for: .milliseconds(100))
        let s2 = await agent.status()
        XCTAssertEqual(s2.state, .connected)
        XCTAssertEqual(s2.attachedCount, 1)
        await agent.stop()
        await second.close()
        _ = try? await task.value
    }

    func testRegisterCarriesPrivateIPFromProvider() async throws {
        let dialer = await ScriptedDialer.make(transports: 1)
        var options = AgentOptions()
        options.dialer = { url, headers in try await dialer.next(url, headers) }
        options.statusProbe = { _, _ in nil }
        options.registerTimeout = .seconds(1)
        options.keepaliveInterval = .seconds(30)
        options.keepaliveTimeout = .seconds(5)
        options.backoffBase = .milliseconds(20)
        options.backoffMax = .milliseconds(20)
        options.backoffJitter = 0
        options.privateIPProvider = { "192.168.31.94" }

        let agent = Agent(config: AgentConfig(
            relayURL: URL(string: "https://relay.test")!, token: "tok", name: "mac-mini"),
            options: options)
        let task = Task { try await agent.run() }
        defer { task.cancel() }

        let first = await dialer.relay(0)
        switch await first.nextEvent(timeout: .seconds(2)) {
        case .event(let data):
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            XCTAssertEqual(obj?["privateIP"] as? String, "192.168.31.94")
        case .timeout, .closed:
            XCTFail("未收到 register 事件")
        }
        try await first.sendEvent(Data(#"{"type":"registered","protoVersion":1,"machineName":"mac-mini","attached":false}"#.utf8))
        await agent.stop()
        await first.close()
        _ = try? await task.value
    }

    func testStopDuringBackoffReturnsCleanly() async throws {
        var options = AgentOptions()
        options.dialer = { _, _ in throw TransportError.closed }
        options.statusProbe = { _, _ in nil }
        options.registerTimeout = .seconds(1)
        options.backoffBase = .seconds(5)
        options.backoffMax = .seconds(5)
        options.backoffJitter = 0

        let agent = Agent(config: AgentConfig(
            relayURL: URL(string: "https://relay.test")!, token: "tok", name: "mac-mini"),
            options: options)
        let task = Task { try await agent.run() }
        defer { task.cancel() }

        // 有界等待：拨号失败后进入 5s 退避（reconnecting）。
        let retryDeadline = ContinuousClock.now + .seconds(2)
        var state = await agent.status().state
        while state != .reconnecting && ContinuousClock.now < retryDeadline {
            try await Task.sleep(for: .milliseconds(10))
            state = await agent.status().state
        }
        XCTAssertEqual(state, .reconnecting, "拨号失败后应进入重连退避")

        await agent.stop()

        // 有界等待：stop 必须打断退避，让状态落定为 stopped。
        let stoppedDeadline = ContinuousClock.now + .seconds(2)
        var finalState = await agent.status().state
        while finalState != .stopped && ContinuousClock.now < stoppedDeadline {
            try await Task.sleep(for: .milliseconds(10))
            finalState = await agent.status().state
        }
        XCTAssertEqual(finalState, .stopped, "stop 中断退避后状态应落定为 stopped")
        guard finalState == .stopped else { return }

        // 状态已是终点值，run() 已执行到最后一行；此时断言它正常返回而非抛错。
        do {
            try await task.value
        } catch {
            XCTFail("stop 中断退避应让 run() 正常返回，实际抛出: \(error)")
        }
    }

    func testLastErrorClearedAfterSuccessfulConnect() async throws {
        let dialer = await ScriptedDialer.make(transports: 1)
        let firstAttempt = FirstAttempt()
        var options = AgentOptions()
        options.dialer = { url, headers in
            if await firstAttempt.shouldFail() { throw TransportError.closed }
            return try await dialer.next(url, headers)
        }
        options.statusProbe = { _, _ in nil }
        options.registerTimeout = .seconds(1)
        options.backoffBase = .milliseconds(20)
        options.backoffMax = .milliseconds(20)
        options.backoffJitter = 0
        let agent = Agent(config: AgentConfig(relayURL: URL(string: "https://relay.test")!,
                                              token: "tok", name: "mac-mini"), options: options)
        let task = Task { try await agent.run() }
        defer { task.cancel() }
        let relay = await dialer.relay(0)
        _ = await relay.nextEvent(timeout: .seconds(2))
        // 第一次拨号失败后、注册成功前：lastError 必须是失败的原始信息，且日志含 Warn 级“连接失败”。
        let before = await agent.status()
        XCTAssertNotNil(before.lastError)
        XCTAssertTrue(agent.logs.snapshot().contains { $0.level == .warn && $0.text.contains("连接失败") })
        try await relay.sendEvent(Data(#"{"type":"registered","protoVersion":1,"machineName":"mac-mini","attached":false}"#.utf8))
        try await Task.sleep(for: .milliseconds(100))
        let status = await agent.status()
        XCTAssertEqual(status.state, .connected)
        XCTAssertNil(status.lastError, "注册成功后 lastError 应清空")
        await agent.stop(); await relay.close()
    }
}

actor FirstAttempt {
    private var count = 0
    func shouldFail() -> Bool { count += 1; return count == 1 }
}

actor ScriptedDialer {
    private var clientSide: [PipeTransport]
    private var relaySide: [PipeTransport]
    private var index = 0

    private init(client: [PipeTransport], relay: [PipeTransport]) {
        clientSide = client
        relaySide = relay
    }

    static func make(transports: Int) async -> ScriptedDialer {
        var client: [PipeTransport] = []
        var relay: [PipeTransport] = []
        for _ in 0..<transports {
            let (a, b) = await PipeTransport.pair()
            client.append(a)
            relay.append(b)
        }
        return ScriptedDialer(client: client, relay: relay)
    }

    func next(_ url: URL, _ headers: [String: String]) async throws -> Transport {
        defer { index += 1 }
        return clientSide[index]
    }

    func relay(_ i: Int) -> Session {
        Session(transport: relaySide[i], role: .initiator, handler: nil)
    }
}
