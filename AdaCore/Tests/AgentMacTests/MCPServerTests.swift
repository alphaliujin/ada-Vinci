import XCTest
@testable import AdaProtocol
@testable import AgentMac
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
        XCTAssertEqual((result["serverInfo"] as? [String: Any])?["name"] as? String, "agent-mac")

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

    func testOverlongLineGetsParseErrorAndServerStops() async throws {
        var registry = ToolRegistry()
        registry.register(Tool(name: "dummy", description: "d", schemaJSON: #"{"type":"object"}"#) { _, _ in
            ["ok": true]
        })
        let configured = registry
        let (ta, tb) = await PipeTransport.pair()
        let served = expectation(description: "serve returned")
        let server = Session(transport: tb, role: .acceptor) { ch, _ in
            Task {
                await MCPServer(channel: ch, registry: configured, lineLimit: 64).serve()
                served.fulfill()
            }
        }
        let client = Session(transport: ta, role: .initiator, handler: nil)
        let ch = try await client.openChannel(Data(#"{"type":"exec"}"#.utf8))

        try await ch.write(Data(repeating: 0x78, count: 200) + Data([0x0a]))
        let response = try await readLine(ch)
        let error = response["error"] as? [String: Any]
        XCTAssertEqual(error?["code"] as? Int, -32700)
        XCTAssertEqual(error?["message"] as? String, "行超长或读取失败")
        XCTAssertNotNil(response["id"] as? NSNull)
        // serve() returns after the scanner error; the caller owns channel cleanup.
        await fulfillment(of: [served], timeout: 2)

        await client.close()
        await server.close()
    }

    /// 读端结束后必须取消在途工具：否则 serve() 会一直等一个无法再送达
    /// 响应的执行（无 timeoutMs 时可能永久），并强引用已死的会话。
    func testInputEndCancelsInFlightTool() async throws {
        let started = expectation(description: "tool started")
        let cancelled = expectation(description: "tool cancelled")
        let served = expectation(description: "serve returned")
        var registry = ToolRegistry()
        registry.register(Tool(name: "block", description: "b", schemaJSON: #"{"type":"object"}"#) { _, _ in
            started.fulfill()
            do { try await Task.sleep(for: .seconds(30)) }
            catch { cancelled.fulfill(); throw CancellationError() }
            return [:]
        })
        let configured = registry
        let (ta, tb) = await PipeTransport.pair()
        let server = Session(transport: tb, role: .acceptor) { ch, _ in
            Task {
                await MCPServer(channel: ch, registry: configured).serve()
                served.fulfill()
            }
        }
        let client = Session(transport: ta, role: .initiator, handler: nil)
        let ch = try await client.openChannel(Data(#"{"type":"exec"}"#.utf8))
        try await send(ch, #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"block","arguments":{}}}"#)
        await fulfillment(of: [started], timeout: 2)

        // 模拟 MCP 客户端断开：传输关闭 → 服务端通道被 kill → 读循环结束。
        await client.close()
        await fulfillment(of: [cancelled, served], timeout: 2)
        await server.close()
    }

    /// 对端停读耗尽发送窗口时，exec 必须在有界时间内返回：旧实现会
    /// 永久挂在 reserveCredit 上，钉死整个串行 exec worker。
    func testExecReturnsWhenPeerStopsReading() async throws {
        let execTool = execRegistry(ExecOptions(maxOutputBytes: 4 << 20,
                                                readGrace: .milliseconds(100)))
            .tool(named: "exec")!
        var registry = ToolRegistry()
        let returned = expectation(description: "exec returned")
        registry.register(Tool(name: "run", description: "r", schemaJSON: #"{"type":"object"}"#) { args, context in
            defer { returned.fulfill() }
            return try await execTool.run(args, context)
        })
        let (client, ch) = try await start(registry)

        // 700 KiB 远超 256 KiB 初始窗口；本端不读取、不归还 WINDOW。
        try await send(ch, #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"run","arguments":{"command":"yes x | head -c 700000"}}}"#)
        await fulfillment(of: [returned], timeout: 5)
        await client.close()
    }

    func testCoalescedLinesInOneWriteAreBothProcessed() async throws {
        let registry = ToolRegistry()
        let (client, ch) = try await start(registry)
        let reader = ClientLineReader(ch)

        var batch = Data()
        batch.append(Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8))
        batch.append(0x0a)
        batch.append(Data(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#.utf8))
        batch.append(0x0a)
        try await ch.write(batch)

        let first = try await reader.readLine()
        let second = try await reader.readLine()
        XCTAssertEqual(first["id"] as? Int, 1)
        XCTAssertEqual(second["id"] as? Int, 2)
        XCTAssertNotNil(first["result"])
        XCTAssertNotNil(second["result"])
        await client.close()
    }
}

/// 保留跨调用的残余字节，验证一个通道 chunk 里的多行都能被逐行读出。
private final class ClientLineReader {
    private var buffer = Data()
    private let channel: Channel

    init(_ channel: Channel) { self.channel = channel }

    func readLine() async throws -> [String: Any] {
        while true {
            if let index = buffer.firstIndex(of: 0x0a) {
                let line = Data(buffer[..<index])
                buffer.removeSubrange(...index)
                if line.isEmpty { continue }
                return try JSONSerialization.jsonObject(with: line) as! [String: Any]
            }
            guard let chunk = try await channel.read() else { throw ChannelError.closedPipe }
            buffer.append(chunk)
        }
    }
}
