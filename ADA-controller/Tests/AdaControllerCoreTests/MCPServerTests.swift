import XCTest
@testable import AdaControllerCore

/// 并发安全的假路由：tools/call 可按机器注入延迟（可被取消打断），
/// 所有状态经锁保护（跨机器并行派发后 call 会并发进入）。
final class MCPFakeRouter: MachineRouting, @unchecked Sendable {
    private let lock = NSLock()
    private var _lastMachine = ""
    private var _lastTool = ""
    private var _lastArguments = Data()
    private var _cancelledMachines: [String] = []
    private var _machinesCalled: [String: Int] = [:]
    private var _error: Error?
    private var _blocks = false
    private var _delayByMachine: [String: Duration] = [:]
    private var _gateClosed = false
    private var _gateWaiters: [CheckedContinuation<Void, Never>] = []
    private var _result: Data?
    private var _emitsStreamingOutput = true
    var onCallStart: (@Sendable () -> Void)?

    var lastMachine: String { withLock { _lastMachine } }
    var lastTool: String { withLock { _lastTool } }
    var lastArguments: Data { withLock { _lastArguments } }
    var cancelledMachines: [String] { withLock { _cancelledMachines } }
    var machinesCalled: [String: Int] { withLock { _machinesCalled } }
    var error: Error? {
        get { withLock { _error } }
        set { withLock { _error = newValue } }
    }
    var blocks: Bool {
        get { withLock { _blocks } }
        set { withLock { _blocks = newValue } }
    }
    var delayByMachine: [String: Duration] {
        get { withLock { _delayByMachine } }
        set { withLock { _delayByMachine = newValue } }
    }
    var result: Data? {
        get { withLock { _result } }
        set { withLock { _result = newValue } }
    }
    var emitsStreamingOutput: Bool {
        get { withLock { _emitsStreamingOutput } }
        set { withLock { _emitsStreamingOutput = newValue } }
    }

    /// 闸住后续所有 call 直到 releaseCalls()：测试用，确定化"并发槽占满"
    /// 时刻（排队与在途的精确配比不依赖调度时序）。
    func holdCalls() { withLock { _gateClosed = true } }
    func releaseCalls() {
        let waiters = withLock {
            _gateClosed = false
            let waiters = _gateWaiters
            _gateWaiters = []
            return waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func call(machine: String, token: UUID, tool: String, arguments: Data,
              onOutput: (@Sendable (String, Data) -> Void)?) async throws -> Data {
        onCallStart?()
        let (delay, shouldBlock, thrownError) = withLock {
            (_delayByMachine[machine] ?? .zero, _blocks, _error)
        }
        withLock {
            _lastMachine = machine; _lastTool = tool; _lastArguments = arguments
            _machinesCalled[machine, default: 0] += 1
        }
        await gateWait()
        if emitsStreamingOutput {
            onOutput?("ada/stdout", Data("hi".utf8))
        }
        if delay > .zero {
            do { try await Task.sleep(for: delay) } catch { throw CancellationError() }
        }
        if shouldBlock {
            do { try await Task.sleep(for: .seconds(5)) }
            catch { throw CancellationError() }
        }
        if let thrownError { throw thrownError }
        if let result = withLock({ _result }) { return result }
        return try JSONSerialization.data(withJSONObject: ["exitCode": 0, "truncated": false])
    }
    func cancel(machine: String, token: UUID) async {
        withLock { _cancelledMachines.append(machine) }
    }
    func statuses(machines: [String]) async -> [MachineStatus] {
        machines.map { MachineStatus(name: $0, state: .online, channels: 1) }
    }
    func refresh(machines: [String]) async {}
    func reapIdle() async {}

    private func gateWait() async {
        await withCheckedContinuation { continuation in
            withLock {
                if _gateClosed { _gateWaiters.append(continuation) }
                else { continuation.resume() }
            }
        }
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

actor LineSource {
    private var lines: [String]
    private let beforeLast: (@Sendable () async -> Void)?
    init(_ lines: [String], beforeLast: (@Sendable () async -> Void)? = nil) {
        self.lines = lines
        self.beforeLast = beforeLast
    }
    func next() async -> Data? {
        if lines.count == 1, let beforeLast { await beforeLast() }
        guard !lines.isEmpty else { return nil }
        return Data((lines.removeFirst() + "\n").utf8)
    }
}

/// 行发完后挂住 EOF 的行源：用于需要观察"连接仍开着"期间的行为的测试，
/// 观察完毕调用 finish() 才放行 EOF。
actor GatedLineSource {
    private let lines: [Data]
    private var index = 0
    private var eofContinuation: CheckedContinuation<Void, Never>?
    private var finished = false
    init(_ lines: [String]) {
        self.lines = lines.map { Data(($0 + "\n").utf8) }
    }
    func next() async -> Data? {
        guard index < lines.count else {
            if finished { return nil }
            await withCheckedContinuation { eofContinuation = $0 }
            return nil
        }
        defer { index += 1 }
        return lines[index]
    }
    func finish() {
        finished = true
        eofContinuation?.resume()
        eofContinuation = nil
    }
}

actor LineSink {
    private(set) var objects: [[String: Any]] = []
    func add(_ data: Data) {
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            objects.append(object)
        }
    }
    /// 轮询等待至少收到 count 条消息；超时返回 false（测试不无限挂起）。
    func waitUntil(count: Int, timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while objects.count < count {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }
}

final class MCPServerTests: XCTestCase {
    func testInitializeListCallAndMachineStripping() async throws {
        let router = MCPFakeRouter()
        let source = GatedLineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"m","command":"echo"}}}"#,
        ])
        let sink = LineSink()
        let server = MCPServer(router: router) { data in await sink.add(data) }
        async let finished = server.run { await source.next() }

        let gotAll = await sink.waitUntil(count: 3)
        XCTAssertTrue(gotAll, "initialize、tools/list 与 tools/call 都应收到响应")
        await source.finish()
        await finished

        let lines = await sink.objects
        XCTAssertEqual(lines.count, 3)
        let initResult = lines[0]["result"] as? [String: Any]
        XCTAssertEqual(initResult?["protocolVersion"] as? String, "2025-06-18")
        XCTAssertEqual((initResult?["serverInfo"] as? [String: Any])?["name"] as? String, "ada")
        XCTAssertEqual((initResult?["serverInfo"] as? [String: Any])?["version"] as? String, "0.1.0")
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
        let router = MCPFakeRouter()
        let source = LineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"command":"x"}}}"#,
        ])
        let sink = LineSink()
        let server = MCPServer(router: router) { data in await sink.add(data) }
        await server.run { await source.next() }
        let lines = await sink.objects
        XCTAssertEqual(((lines[0]["error"] as? [String: Any])?["code"]) as? Int, -32602)
        XCTAssertEqual(router.lastMachine, "")
    }

    /// 绑定列表内的机器照常执行：允许列表只做过滤，不改变合法调用的路由。
    func testAllowedMachineCallIsRouted() async throws {
        let router = MCPFakeRouter()
        let source = GatedLineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"m1","command":"echo"}}}"#,
        ])
        let sink = LineSink()
        let server = MCPServer(router: router, allowedMachines: ["m1", "m2"]) { data in
            await sink.add(data)
        }
        async let finished = server.run { await source.next() }

        let gotResult = await sink.waitUntil(count: 1)
        XCTAssertTrue(gotResult, "合法调用应收到响应")
        await source.finish()
        await finished

        XCTAssertEqual(router.lastMachine, "m1")
        XCTAssertEqual(router.machinesCalled, ["m1": 1])
        let lines = await sink.objects
        XCTAssertNil(lines[0]["error"])
        XCTAssertNotNil(lines[0]["result"])
    }

    /// 直连 exec 把 stdout/stderr/exitCode 放在结果里；MCP 文本必须全部呈现，
    /// 不能因为流式通知为空就丢失输出。
    func testDirectExecResultSurfacesStdoutStderrAndExitCode() async throws {
        let router = MCPFakeRouter()
        router.emitsStreamingOutput = false
        router.result = try JSONSerialization.data(withJSONObject: [
            "exitCode": 2, "truncated": true,
            "stdout": "hello\n", "stderr": "warn\n",
        ])
        let source = GatedLineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"m1","command":"false"}}}"#,
        ])
        let sink = LineSink()
        let server = MCPServer(router: router, allowedMachines: ["m1"]) { data in
            await sink.add(data)
        }
        async let finished = server.run { await source.next() }

        let gotResult = await sink.waitUntil(count: 1)
        XCTAssertTrue(gotResult, "直连 exec 应收到响应")
        await source.finish()
        await finished

        let lines = await sink.objects
        let result = try XCTUnwrap(lines[0]["result"] as? [String: Any])
        let content = try XCTUnwrap((result["content"] as? [[String: Any]])?.first)
        let text = try XCTUnwrap(content["text"] as? String)
        XCTAssertTrue(text.contains("hello"), text)
        XCTAssertTrue(text.contains("warn"), text)
        XCTAssertTrue(text.contains("[exitCode] 2"), text)
        XCTAssertTrue(text.contains("[truncated]"), text)
        // structuredContent 与 relay 契约一致：不额外暴露 stdout/stderr 键。
        let structured = try XCTUnwrap(result["structuredContent"] as? [String: Any])
        XCTAssertNil(structured["stdout"])
        XCTAssertNil(structured["stderr"])
        XCTAssertEqual(structured["exitCode"] as? Int, 2)
        XCTAssertEqual(structured["truncated"] as? Bool, true)
    }

    /// 绑定列表外的 machine 在准入阶段被拒绝：回 -32602，绝不触达 router。
    func testUnboundMachineIsRejectedBeforeRouting() async throws {
        let router = MCPFakeRouter()
        let source = LineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"other-host","command":"whoami"}}}"#,
        ])
        let sink = LineSink()
        let server = MCPServer(router: router, allowedMachines: ["m1"]) { data in
            await sink.add(data)
        }
        await server.run { await source.next() }

        let lines = await sink.objects
        XCTAssertEqual(((lines[0]["error"] as? [String: Any])?["code"]) as? Int, -32602)
        let message = (lines[0]["error"] as? [String: Any])?["message"] as? String
        XCTAssertTrue(message?.contains("不在本会话绑定") == true,
                      "拒绝消息应说明会话绑定限制：\(message ?? "nil")")
        XCTAssertEqual(router.lastMachine, "")
        XCTAssertEqual(router.machinesCalled, [:])
    }

    /// 复合身份键（主机名（私网IP））绑定时，machine 传主机名、IP 或半角写法
    /// 都应解析回规范标识后再路由。
    func testMachineAliasesResolveToBoundCanonicalKey() async throws {
        let key = "WIN-LA874NJ8C95（10.67.58.241）"
        let router = MCPFakeRouter()
        let source = GatedLineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"WIN-LA874NJ8C95","command":"echo"}}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"10.67.58.241","command":"echo"}}}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"win-la874nj8c95(10.67.58.241)","command":"echo"}}}"#,
        ])
        let sink = LineSink()
        let server = MCPServer(router: router, allowedMachines: [key]) { data in
            await sink.add(data)
        }
        async let finished = server.run { await source.next() }
        let gotResult = await sink.waitUntil(count: 3)
        XCTAssertTrue(gotResult, "三个别名调用都应收到响应")
        await source.finish()
        await finished

        let lines = await sink.objects
        XCTAssertEqual(lines.count, 3)
        for line in lines {
            XCTAssertNil(line["error"], "别名应解析成功：\(line)")
            XCTAssertNotNil(line["result"])
        }
        XCTAssertEqual(router.machinesCalled, [key: 3],
                       "路由必须使用绑定中保存的规范标识")
    }

    /// 一个主机名别名命中多台绑定机器时拒绝，不静默选一台。
    func testAmbiguousMachineAliasIsRejectedWithCandidates() async throws {
        let a = "alpha（10.0.0.1）"
        let b = "alpha（10.0.0.2）"
        let router = MCPFakeRouter()
        let source = LineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"alpha","command":"echo"}}}"#,
        ])
        let sink = LineSink()
        let server = MCPServer(router: router, allowedMachines: [a, b]) { data in
            await sink.add(data)
        }
        await server.run { await source.next() }

        let lines = await sink.objects
        XCTAssertEqual(((lines[0]["error"] as? [String: Any])?["code"]) as? Int, -32602)
        let message = (lines[0]["error"] as? [String: Any])?["message"] as? String
        XCTAssertTrue(message?.contains(a) == true, "应回显候选：\(message ?? "nil")")
        XCTAssertTrue(message?.contains(b) == true, "应回显候选：\(message ?? "nil")")
        XCTAssertEqual(router.machinesCalled, [:])
    }

    /// 未绑定机器的拒绝消息应列出可用的 machine 取值，便于调用方一次纠正。
    func testUnboundMachineErrorListsAvailableMachines() async throws {
        let key = "WIN-LA874NJ8C95（10.67.58.241）"
        let router = MCPFakeRouter()
        let source = LineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"other-host","command":"whoami"}}}"#,
        ])
        let sink = LineSink()
        let server = MCPServer(router: router, allowedMachines: [key]) { data in
            await sink.add(data)
        }
        await server.run { await source.next() }

        let lines = await sink.objects
        XCTAssertEqual(((lines[0]["error"] as? [String: Any])?["code"]) as? Int, -32602)
        let message = (lines[0]["error"] as? [String: Any])?["message"] as? String
        XCTAssertTrue(message?.contains("不在本会话绑定") == true,
                      "拒绝消息应说明会话绑定限制：\(message ?? "nil")")
        XCTAssertTrue(message?.contains(key) == true,
                      "拒绝消息应回显可用 machine：\(message ?? "nil")")
        XCTAssertEqual(router.machinesCalled, [:])
    }

    /// 额外别名（如直连机器的 host）解析回规范机器名后路由。
    func testAdditionalMachineAliasResolvesToCanonicalName() async throws {
        let router = MCPFakeRouter()
        let source = GatedLineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"10.1.1.9","command":"echo"}}}"#,
        ])
        let sink = LineSink()
        let server = MCPServer(router: router, allowedMachines: ["vps"],
                               machineAliases: ["vps": ["10.1.1.9"]]) { data in
            await sink.add(data)
        }
        async let finished = server.run { await source.next() }
        let gotResult = await sink.waitUntil(count: 1)
        XCTAssertTrue(gotResult, "额外别名调用应收到响应")
        await source.finish()
        await finished

        let lines = await sink.objects
        XCTAssertNil(lines[0]["error"], "额外别名应解析成功：\(lines[0])")
        XCTAssertEqual(router.machinesCalled, ["vps": 1])
    }

    /// 空允许列表（异常但应 fail closed）拒绝所有远端调用。
    func testEmptyAllowedListRejectsAllMachines() async throws {
        let router = MCPFakeRouter()
        let source = LineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"m1","command":"x"}}}"#,
        ])
        let sink = LineSink()
        let server = MCPServer(router: router, allowedMachines: []) { data in
            await sink.add(data)
        }
        await server.run { await source.next() }

        let lines = await sink.objects
        XCTAssertEqual(((lines[0]["error"] as? [String: Any])?["code"]) as? Int, -32602)
        XCTAssertEqual(router.machinesCalled, [:])
    }

    func testToolErrorBecomesIsErrorContent() async throws {
        let router = MCPFakeRouter()
        router.error = MachineSessionError.unknownMachine
        let source = GatedLineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"m","command":"x"}}}"#,
        ])
        let sink = LineSink()
        let server = MCPServer(router: router) { data in await sink.add(data) }
        async let finished = server.run { await source.next() }

        let gotResult = await sink.waitUntil(count: 1)
        XCTAssertTrue(gotResult, "工具失败也应回 isError 响应")
        await source.finish()
        await finished
        let result = (await sink.objects)[0]["result"] as? [String: Any]
        XCTAssertEqual(result?["isError"] as? Bool, true)
    }

    func testCancellationReachesRouter() async throws {
        let router = MCPFakeRouter()
        router.blocks = true
        // 取消必须在 tools/call 真正开始后才送达，否则会走早取消分支
        //（见下一个测试：早取消不得触碰共享机器会话）。
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        router.onCallStart = { startedContinuation.yield(()) }
        let source = LineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"m","command":"x"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#,
        ], beforeLast: {
            var iterator = started.makeAsyncIterator()
            _ = await iterator.next()
        })
        let sink = LineSink()
        let server = MCPServer(router: router) { data in await sink.add(data) }
        await server.run { await source.next() }
        XCTAssertEqual(router.cancelledMachines, ["m"])
    }

    /// 早于 tools/call 到达的取消不得转发到机器会话：会话由多个客户端
    /// 共享，转发会误杀别的客户端正在执行的调用。
    func testEarlyCancellationDoesNotCancelAnotherClientsCall() async throws {
        let router = MCPFakeRouter()
        let source = LineSource([
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":9}}"#,
            #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"m","command":"x"}}}"#,
        ])
        let sink = LineSink()
        let server = MCPServer(router: router) { data in await sink.add(data) }
        await server.run { await source.next() }
        XCTAssertEqual(router.cancelledMachines, [])
        XCTAssertEqual(router.lastMachine, "", "早取消的请求不应执行")
        let objects = await sink.objects
        XCTAssertTrue(objects.isEmpty, "取消后不得应答")
    }

    /// MCP 规定服务端不得应答已取消的请求：router.call 抛出
    /// CancellationError 时不能把 isError 结果回写给客户端。
    func testCancelledCallSendsNoResponse() async throws {
        let router = MCPFakeRouter()
        router.blocks = true
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        router.onCallStart = { startedContinuation.yield(()) }
        let source = LineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"m","command":"x"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#,
        ], beforeLast: {
            var iterator = started.makeAsyncIterator()
            _ = await iterator.next()
        })
        let sink = LineSink()
        let server = MCPServer(router: router) { data in await sink.add(data) }
        await server.run { await source.next() }

        let objects = await sink.objects
        XCTAssertTrue(objects.isEmpty, "取消后不应发送任何响应，实际收到: \(objects)")
        XCTAssertTrue(router.cancelledMachines.contains("m"))
    }

    /// 不同机器的 tools/call 并行执行：两机各延迟 500ms，
    /// 总耗时应远小于串行的 1s。
    func testParallelCallsToDifferentMachines() async throws {
        let router = MCPFakeRouter()
        router.delayByMachine = ["m1": .milliseconds(500), "m2": .milliseconds(500)]
        let source = GatedLineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"m1","command":"x"}}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"m2","command":"x"}}}"#,
        ])
        let sink = LineSink()
        let server = MCPServer(router: router) { data in await sink.add(data) }
        let clock = ContinuousClock()
        let start = clock.now
        async let finished = server.run { await source.next() }
        let gotBoth = await sink.waitUntil(count: 2)
        let elapsed = clock.now - start
        await source.finish()
        await finished

        XCTAssertTrue(gotBoth, "两个调用都应在超时内完成")
        XCTAssertLessThan(elapsed, .milliseconds(800),
                          "两机各 500ms 应并行完成，串行至少需要 1s")
        XCTAssertEqual(router.machinesCalled, ["m1": 1, "m2": 1])
        let lines = await sink.objects
        XCTAssertEqual(lines.count, 2)
        for line in lines {
            let result = line["result"] as? [String: Any]
            XCTAssertEqual(result?["isError"] as? Bool, false)
        }
    }

    /// ping 不占并发槽：慢调用（2s）进行中 ping 应立即应答，
    /// 且响应先于慢调用的结果。
    func testPingNotBlockedBySlowCall() async throws {
        let router = MCPFakeRouter()
        router.delayByMachine = ["m": .seconds(2)]
        let source = GatedLineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"m","command":"x"}}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#,
        ])
        let sink = LineSink()
        let server = MCPServer(router: router) { data in await sink.add(data) }
        let clock = ContinuousClock()
        let start = clock.now
        async let finished = server.run { await source.next() }
        let gotPing = await sink.waitUntil(count: 1)
        let pingElapsed = clock.now - start
        XCTAssertTrue(gotPing)
        XCTAssertLessThan(pingElapsed, .milliseconds(1000),
                          "ping 不应被 2s 的慢调用阻塞")
        let gotCall = await sink.waitUntil(count: 2, timeout: .seconds(6))
        await source.finish()
        await finished

        XCTAssertTrue(gotCall)
        let lines = await sink.objects
        XCTAssertEqual((lines[0]["id"] as? NSNumber)?.intValue, 2, "ping 响应应先于慢调用结果")
        XCTAssertEqual((lines[1]["id"] as? NSNumber)?.intValue, 1)
        XCTAssertEqual(((lines[1]["result"] as? [String: Any])?["isError"]) as? Bool, false)
    }

    /// EOF 语义：排队但尚未派发的调用必须丢弃，不能在客户端断开后执行远端命令。
    func testEOFDropsQueuedCallsWithoutDispatching() async throws {
        let router = MCPFakeRouter()
        router.holdCalls()
        let source = GatedLineSource((1...5).map { id in
            #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"exec","arguments":{"machine":"m\#(id)","command":"x"}}}"#
        })
        let sink = LineSink()
        let server = MCPServer(router: router) { data in await sink.add(data) }
        async let finished = server.run { await source.next() }

        // 4 个并发槽被占满：m1...m4 已进入 router，m5 仍在待办队列。
        let fourStarted = await waitUntil(timeout: .seconds(3)) {
            router.machinesCalled.count == 4
        }
        XCTAssertTrue(fourStarted, "应有 4 个调用占满并发槽")

        await source.finish()
        let cancelled = await waitUntil(timeout: .seconds(3)) {
            router.cancelledMachines.count == 4
        }
        XCTAssertTrue(cancelled, "EOF 应取消全部在途调用")
        router.releaseCalls()
        await finished

        XCTAssertNil(router.machinesCalled["m5"], "EOF 后不得派发排队中的调用")
        XCTAssertEqual(router.machinesCalled.values.reduce(0, +), 4)
    }

    /// 待办上限 64：闸住全部调用后灌 70 条 tools/call——恰好 64 条被接受
    /// （最多 4 在途 + 其余排队），6 条立即收到 -32603；读循环不断连，
    /// 闸门期间 ping 正常响应（直答请求内联处理、不计入待办上限）。
    /// 释放闸门后 64 条结果全部送达：无丢失、无挂起。
    func testQueueLimitRejectsWithoutKillingReader() async throws {
        let router = MCPFakeRouter()
        router.holdCalls()
        var lines: [String] = (1...70).map { id in
            #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"exec","arguments":{"machine":"m","command":"x"}}}"#
        }
        lines.append(#"{"jsonrpc":"2.0","id":999,"method":"ping"}"#)
        let source = GatedLineSource(lines)
        let sink = LineSink()
        let server = MCPServer(router: router) { data in await sink.add(data) }
        async let finished = server.run { await source.next() }

        // 闸门期间不会产生任何调用结果：恰好 6 条拒绝 + 1 条 ping。
        let gotRejectionsAndPing = await sink.waitUntil(count: 7)
        XCTAssertTrue(gotRejectionsAndPing, "读循环应在闸门期间完成灌入与拒绝")
        let duringGate = await sink.objects
        let errors = duringGate.filter { $0["error"] != nil }
        XCTAssertEqual(errors.count, 6, "64 条（排队+在途）满员后应恰好拒绝 6 条")
        for error in errors {
            XCTAssertEqual(((error["error"] as? [String: Any])?["code"]) as? Int, -32603)
            XCTAssertEqual(((error["error"] as? [String: Any])?["message"]) as? String, "请求过多，请稍后重试")
        }
        let ping = duringGate.first { ($0["id"] as? NSNumber)?.intValue == 999 }
        XCTAssertNotNil(ping?["result"], "超限拒绝后 reader 仍存活，ping 应正常响应")
        XCTAssertNil(ping?["error"])

        router.releaseCalls()
        let allDone = await sink.waitUntil(count: 71, timeout: .seconds(5))
        await source.finish()
        await finished
        XCTAssertTrue(allDone, "释放闸门后 64 条结果应全部送达")
        let objects = await sink.objects
        XCTAssertEqual(objects.count, 71, "64 结果 + 6 拒绝 + 1 ping，无丢失、无挂起")
        let results = objects.filter { ($0["result"] as? [String: Any])?["isError"] != nil }
        XCTAssertEqual(results.count, 64)
        let pingIndex = objects.firstIndex { ($0["id"] as? NSNumber)?.intValue == 999 }
        let firstResultIndex = objects.firstIndex { ($0["result"] as? [String: Any])?["isError"] != nil }
        XCTAssertNotNil(pingIndex)
        XCTAssertNotNil(firstResultIndex)
        if let pingIndex, let firstResultIndex {
            XCTAssertLessThan(pingIndex, firstResultIndex, "ping 应在任何调用完成前应答")
        }
    }

    /// 早取消表上限 64（丢最旧）：65 条早取消后，最旧的 id=1 已被挤出，
    /// 其请求照常执行；仍在表中的 id=2 静默放弃且不触碰共享会话。
    func testPendingCapDropsOldestEarlyCancel() async throws {
        let router = MCPFakeRouter()
        var lines: [String] = (1...65).map { id in
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":\#(id)}}"#
        }
        lines.append(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"m1","command":"x"}}}"#)
        lines.append(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"m2","command":"x"}}}"#)
        // 等到 id=1 的结果落地再放行 EOF：避免 EOF 取消恰好在途的调用，
        // 使 cancelledMachines 断言聚焦"早取消不得触碰共享会话"本身。
        let source = GatedLineSource(lines)
        let sink = LineSink()
        let server = MCPServer(router: router) { data in await sink.add(data) }
        async let finished = server.run { await source.next() }
        let gotResult = await sink.waitUntil(count: 1)
        await source.finish()
        await finished
        XCTAssertTrue(gotResult)

        let objects = await sink.objects
        XCTAssertEqual(objects.count, 1, "id=1 执行并应答；id=2 早取消静默放弃")
        XCTAssertEqual((objects[0]["id"] as? NSNumber)?.intValue, 1)
        XCTAssertNotNil(objects[0]["result"])
        XCTAssertEqual(router.machinesCalled, ["m1": 1])
        XCTAssertEqual(router.cancelledMachines, [])
    }

    func testToolCatalogHasElevenToolsWithRequiredMachineFirst() throws {
        XCTAssertEqual(ToolCatalog.tools.count, 11)
        XCTAssertEqual(ToolCatalog.tools.map(\.name), [
            "exec", "file_read", "file_write", "file_edit", "file_list",
            "file_stat", "file_delete", "process_list", "process_kill",
            "system_info", "system_keep_awake",
        ])
        for tool in ToolCatalog.tools {
            let schema = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: Data(tool.schemaJSON.utf8)) as? [String: Any])
            let required = schema["required"] as? [String]
            XCTAssertEqual(required?.first, "machine", "\(tool.name) 应把 machine 列为必填首参")
            let properties = schema["properties"] as? [String: Any]
            XCTAssertNotNil(properties?["machine"], "\(tool.name) 应声明 machine 属性")
        }
        let keepAwake = try XCTUnwrap(ToolCatalog.tools.first { $0.name == "system_keep_awake" })
        let schema = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(keepAwake.schemaJSON.utf8)) as? [String: Any])
        XCTAssertEqual(schema["required"] as? [String], ["machine", "action"])
        let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
        XCTAssertEqual((properties["action"] as? [String: Any])?["enum"] as? [String],
                       ["on", "off", "status", "wake"])
        let duration = try XCTUnwrap(properties["durationSec"] as? [String: Any])
        XCTAssertEqual(duration["minimum"] as? Int, 1)
        XCTAssertEqual(duration["maximum"] as? Int, 86400)
        XCTAssertEqual(duration["default"] as? Int, 1800)
    }

    func testPingAndUnknownMethod() async throws {
        let router = MCPFakeRouter()
        let source = LineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"resources/list"}"#,
        ])
        let sink = LineSink()
        let server = MCPServer(router: router) { data in await sink.add(data) }
        await server.run { await source.next() }
        let lines = await sink.objects
        XCTAssertEqual(lines.count, 2)
        XCTAssertNotNil(lines[0]["result"])
        XCTAssertNil(lines[0]["error"])
        XCTAssertEqual(((lines[1]["error"] as? [String: Any])?["code"]) as? Int, -32601)
    }
}
