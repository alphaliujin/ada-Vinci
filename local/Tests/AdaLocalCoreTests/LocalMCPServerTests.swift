import XCTest
@testable import AdaLocalCore

final class FakeRouter: MachineRouting, @unchecked Sendable {
    var lastMachine = ""
    var lastTool = ""
    var lastArguments = Data()
    var cancelledMachines: [String] = []
    var error: Error?
    var blocks = false

    func call(machine: String, tool: String, arguments: Data,
              onOutput: (@Sendable (String, Data) -> Void)?) async throws -> Data {
        lastMachine = machine; lastTool = tool; lastArguments = arguments
        onOutput?("ada/stdout", Data("hi".utf8))
        if blocks {
            do { try await Task.sleep(for: .seconds(5)) }
            catch { throw CancellationError() }
        }
        if let error { throw error }
        return try JSONSerialization.data(withJSONObject: ["exitCode": 0, "truncated": false])
    }
    func cancel(machine: String) async { cancelledMachines.append(machine) }
    func statuses(machines: [String]) async -> [MachineStatus] {
        machines.map { MachineStatus(name: $0, state: .online, channels: 1) }
    }
    func refresh(machines: [String]) async {}
    func reapIdle() async {}
}

actor LineSource {
    private var lines: [String]
    init(_ lines: [String]) { self.lines = lines }
    func next() -> Data? {
        guard !lines.isEmpty else { return nil }
        return Data((lines.removeFirst() + "\n").utf8)
    }
}

actor LineSink {
    private(set) var objects: [[String: Any]] = []
    func add(_ data: Data) {
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            objects.append(object)
        }
    }
}

final class LocalMCPServerTests: XCTestCase {
    func testInitializeListCallAndMachineStripping() async throws {
        let router = FakeRouter()
        let source = LineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"m","command":"echo"}}}"#,
        ])
        let sink = LineSink()
        let server = LocalMCPServer(router: router) { data in await sink.add(data) }
        await server.run { await source.next() }

        let lines = await sink.objects
        XCTAssertEqual(lines.count, 3)
        let initResult = lines[0]["result"] as? [String: Any]
        XCTAssertEqual(initResult?["protocolVersion"] as? String, "2025-06-18")
        XCTAssertEqual((initResult?["serverInfo"] as? [String: Any])?["name"] as? String, "ada-local")
        let tools = (lines[1]["result"] as? [String: Any])?["tools"] as? [[String: Any]]
        XCTAssertTrue(tools?.contains { $0["name"] as? String == "exec" } == true)
        XCTAssertEqual(router.lastMachine, "m")
        XCTAssertFalse(String(decoding: router.lastArguments, as: UTF8.self).contains("machine"))
        let result = lines[2]["result"] as? [String: Any]
        XCTAssertEqual(result?["isError"] as? Bool, false)
        let content = result?["content"] as? [[String: Any]]
        XCTAssertEqual(content?.first?["text"] as? String, "hi")
        XCTAssertNotNil(result?["structuredContent"])
    }

    func testMissingMachineIsProtocolError() async throws {
        let router = FakeRouter()
        let source = LineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"command":"x"}}}"#,
        ])
        let sink = LineSink()
        let server = LocalMCPServer(router: router) { data in await sink.add(data) }
        await server.run { await source.next() }
        let lines = await sink.objects
        XCTAssertEqual(((lines[0]["error"] as? [String: Any])?["code"]) as? Int, -32602)
        XCTAssertEqual(router.lastMachine, "")
    }

    func testToolErrorBecomesIsErrorContent() async throws {
        let router = FakeRouter()
        router.error = MachineSessionError.unknownMachine
        let source = LineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"m","command":"x"}}}"#,
        ])
        let sink = LineSink()
        let server = LocalMCPServer(router: router) { data in await sink.add(data) }
        await server.run { await source.next() }
        let result = (await sink.objects)[0]["result"] as? [String: Any]
        XCTAssertEqual(result?["isError"] as? Bool, true)
    }

    func testCancellationReachesRouter() async throws {
        let router = FakeRouter()
        router.blocks = true
        let source = LineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"m","command":"x"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#,
        ])
        let sink = LineSink()
        let server = LocalMCPServer(router: router) { data in await sink.add(data) }
        await server.run { await source.next() }
        XCTAssertEqual(router.cancelledMachines, ["m"])
    }

    /// MCP 规定服务端不得应答已取消的请求：router.call 抛出
    /// CancellationError 时不能把 isError 结果回写给客户端。
    func testCancelledCallSendsNoResponse() async throws {
        let router = FakeRouter()
        router.blocks = true
        let source = LineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"m","command":"x"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#,
        ])
        let sink = LineSink()
        let server = LocalMCPServer(router: router) { data in await sink.add(data) }
        await server.run { await source.next() }

        let objects = await sink.objects
        XCTAssertTrue(objects.isEmpty, "取消后不应发送任何响应，实际收到: \(objects)")
        XCTAssertTrue(router.cancelledMachines.contains("m"))
    }

    func testToolCatalogHasTenToolsWithRequiredMachineFirst() throws {
        XCTAssertEqual(ToolCatalog.tools.count, 10)
        XCTAssertEqual(ToolCatalog.tools.map(\.name), [
            "exec", "file_read", "file_write", "file_edit", "file_list",
            "file_stat", "file_delete", "process_list", "process_kill", "system_info",
        ])
        for tool in ToolCatalog.tools {
            let schema = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: Data(tool.schemaJSON.utf8)) as? [String: Any])
            let required = schema["required"] as? [String]
            XCTAssertEqual(required?.first, "machine", "\(tool.name) 应把 machine 列为必填首参")
            let properties = schema["properties"] as? [String: Any]
            XCTAssertNotNil(properties?["machine"], "\(tool.name) 应声明 machine 属性")
        }
    }

    func testPingAndUnknownMethod() async throws {
        let router = FakeRouter()
        let source = LineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"resources/list"}"#,
        ])
        let sink = LineSink()
        let server = LocalMCPServer(router: router) { data in await sink.add(data) }
        await server.run { await source.next() }
        let lines = await sink.objects
        XCTAssertEqual(lines.count, 2)
        XCTAssertNotNil(lines[0]["result"])
        XCTAssertNil(lines[0]["error"])
        XCTAssertEqual(((lines[1]["error"] as? [String: Any])?["code"]) as? Int, -32601)
    }
}
