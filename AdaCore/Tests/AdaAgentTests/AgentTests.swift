import XCTest
@testable import AdaProtocol
@testable import AdaTransport
@testable import AdaAgent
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
