import XCTest
@testable import AdaProtocol
@testable import AdaAgent
import TestSupport

final class MCPServerTests: XCTestCase {
    private func start(_ registry: ToolRegistry) async throws -> (Session, Channel) {
        let (ta, tb) = await PipeTransport.pair()
        let server = Session(transport: tb, role: .acceptor) { ch, _ in
            Task { await MCPServer(channel: ch, registry: registry).serve() }
        }
        let client = Session(transport: ta, role: .initiator, handler: nil)
        let ch = try await client.openChannel(Data(#"{"type":"exec"}"#.utf8))
        _ = server
        return (client, ch)
    }

    private func readLine(_ ch: Channel) async throws -> [String: Any] {
        var buf = Data()
        while true {
            guard let chunk = try await ch.read() else { throw ChannelError.closedPipe }
            buf.append(chunk)
            if let idx = buf.firstIndex(of: 0x0a) {
                return try JSONSerialization.jsonObject(with: Data(buf[..<idx])) as! [String: Any]
            }
        }
    }

    private func send(_ ch: Channel, _ json: String) async throws {
        try await ch.write(Data(json.utf8) + Data([0x0a]))
    }

    func testInitializePingListAndErrors() async throws {
        var registry = ToolRegistry()
        registry.register(Tool(name: "dummy", description: "d", schemaJSON: #"{"type":"object"}"#) { _, _ in
            ["ok": true]
        })
        let (client, ch) = try await start(registry)

        try await send(ch, #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#)
        let result = try await readLine(ch)["result"] as! [String: Any]
        XCTAssertEqual(result["protocolVersion"] as? String, "2025-06-18")
        XCTAssertEqual((result["serverInfo"] as? [String: Any])?["name"] as? String, "ada-agent")

        try await send(ch, #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)
        let pong = try await readLine(ch)
        XCTAssertNotNil(pong["result"])

        try await send(ch, #"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#)
        let catalog = try await readLine(ch)
        let tools = (catalog["result"] as! [String: Any])["tools"] as! [[String: Any]]
        XCTAssertEqual(tools.first?["name"] as? String, "dummy")

        try await send(ch, "not-json")
        let parseError = try await readLine(ch)
        XCTAssertEqual(((parseError["error"] as? [String: Any])?["code"]) as? Int, -32700)

        try await send(ch, #"{"jsonrpc":"2.0","id":4,"method":"nope"}"#)
        let unknownMethod = try await readLine(ch)
        XCTAssertEqual(((unknownMethod["error"] as? [String: Any])?["code"]) as? Int, -32601)

        try await send(ch, #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"nope","arguments":{}}}"#)
        let unknownTool = try await readLine(ch)
        XCTAssertEqual(((unknownTool["error"] as? [String: Any])?["code"]) as? Int, -32602)

        await client.close()
    }

    func testCancellationCancelsInFlightTool() async throws {
        let started = expectation(description: "started")
        let cancelled = expectation(description: "cancelled")
        var registry = ToolRegistry()
        registry.register(Tool(name: "block", description: "b", schemaJSON: #"{"type":"object"}"#) { _, _ in
            started.fulfill()
            do { try await Task.sleep(for: .seconds(30)) }
            catch { cancelled.fulfill(); throw CancellationError() }
            return [:]
        })
        let (client, ch) = try await start(registry)
        try await send(ch, #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"block","arguments":{}}}"#)
        await fulfillment(of: [started], timeout: 2)
        try await send(ch, #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":9}}"#)
        await fulfillment(of: [cancelled], timeout: 2)
        let err = try await readLine(ch)
        XCTAssertEqual(((err["error"] as? [String: Any])?["code"]) as? Int, -32001)
        await client.close()
    }
}
