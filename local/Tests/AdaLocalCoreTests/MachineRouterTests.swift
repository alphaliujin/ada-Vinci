import XCTest
@testable import AdaLocalCore
import AdaProtocol

final class OutputAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var stdout = Data()
    private var stderr = Data()

    func append(_ stream: String, _ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        switch stream {
        case "ada/stdout": stdout.append(chunk)
        case "ada/stderr": stderr.append(chunk)
        default: break
        }
    }

    var stdoutText: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: stdout, as: UTF8.self)
    }

    var stderrText: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: stderr, as: UTF8.self)
    }
}

/// 与真实 relay 相同：所有 exec 通道复用同一个 initiator Session。
/// PipeTransport 只支持单消费者，逐次 openExec 新建 Session（如 FakeOpening）
/// 会产生多个并发 reader，故并发探测测试必须走多通道复用单 Session 的形态。
final class SharedSessionOpening: RelayOpening, @unchecked Sendable {
    private let session: Session

    init(transport: Transport) {
        self.session = Session(transport: transport, role: .initiator, handler: nil)
    }

    func openExec(machine: String) async throws -> Channel {
        try await session.openChannel(try OpenPayload(type: .exec, target: machine).json())
    }

    func openForward(machine: String, dialAddr: String) async throws -> Channel {
        try await session.openChannel(
            try OpenPayload(type: .tcpForward, target: machine, dialAddr: dialAddr).json())
    }
}

/// 第一次 openExec 返回通道（供建立会话）；之后的 openExec 一律以
/// unknownMachine 拒绝，模拟「会话失效后探测发现机器已离线」。
final class FailingAfterFirstOpen: RelayOpening, @unchecked Sendable {
    private let session: Session
    private let lock = NSLock()
    private var opens = 0

    init(transport: Transport) {
        self.session = Session(transport: transport, role: .initiator, handler: nil)
    }

    func openExec(machine: String) async throws -> Channel {
        let n: Int = {
            lock.lock()
            defer { lock.unlock() }
            opens += 1
            return opens
        }()
        if n > 1 { throw MachineSessionError.unknownMachine }
        return try await session.openChannel(try OpenPayload(type: .exec, target: machine).json())
    }

    func openForward(machine: String, dialAddr: String) async throws -> Channel {
        throw MachineSessionError.unknownMachine
    }
}

/// 第一个 exec 通道（探测）收到 initialize 后延迟关闭并报 unknownMachine，
/// 之后的通道正常服务 initialize 与 tools/call：
/// 模拟“探测在飞时经 call 建立会话、探测迟到失败”的场景。
final class LateFailingProbeAgent: @unchecked Sendable {
    private let lock = NSLock()
    private var opens = 0
    private var probeInitialized = false

    var receivedProbeInitialize: Bool {
        lock.lock(); defer { lock.unlock() }
        return probeInitialized
    }

    func serve(_ ch: Channel) async {
        let isProbe: Bool = {
            lock.lock(); defer { lock.unlock() }
            opens += 1
            return opens == 1
        }()
        if isProbe {
            await serveProbe(ch)
        } else {
            await serveSession(ch)
        }
        await ch.close()
    }

    private func serveProbe(_ ch: Channel) async {
        var buffer = Data()
        while true {
            let line: Data
            do { line = try await readLine(ch, buffer: &buffer) }
            catch { return }
            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  object["method"] as? String == "initialize" else { continue }
            lock.lock(); probeInitialized = true; lock.unlock()
            try? await Task.sleep(for: .milliseconds(500))
            await ch.close(reason: .unknownMachine)
            return
        }
    }

    private func serveSession(_ ch: Channel) async {
        var buffer = Data()
        while true {
            let line: Data
            do { line = try await readLine(ch, buffer: &buffer) }
            catch { return }
            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let method = object["method"] as? String else { continue }
            let id = object["id"] ?? NSNull()
            if method == "initialize" {
                try? await writeLine(ch, ["jsonrpc": "2.0", "id": id,
                                          "result": ["protocolVersion": "2025-06-18"]])
            } else if method == "tools/call" {
                try? await writeLine(ch, ["jsonrpc": "2.0", "id": id,
                                          "result": ["exitCode": 0, "truncated": false]])
            }
        }
    }

    private func readLine(_ ch: Channel, buffer: inout Data) async throws -> Data {
        while true {
            if let index = buffer.firstIndex(of: 0x0a) {
                let line = Data(buffer[..<index])
                buffer.removeSubrange(...index)
                if line.isEmpty { continue }
                return line
            }
            guard let chunk = try await ch.read() else { throw MachineSessionError.closed }
            buffer.append(chunk)
        }
    }

    private func writeLine(_ ch: Channel, _ object: [String: Any]) async throws {
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0a)
        try await ch.write(data)
    }
}

final class MachineRouterTests: XCTestCase {
    /// 建立内存传输对，并让脚本化 agent 以 acceptor 角色服务 exec 通道。
    private func startAgent(_ agent: ScriptedMCPAgent) async -> (PipeTransport, Session) {
        let (clientTr, agentTr) = await PipeTransport.pair()
        let session = Session(transport: agentTr, role: .acceptor) { ch, _ in
            _ = Task { await agent.serve(ch) }
        }
        return (clientTr, session)
    }

    /// 轮询等待条件成立；超时返回 false，保证测试不会无限挂起。
    private func waitUntil(timeout: Duration = .seconds(2),
                           _ predicate: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return predicate()
    }

    func testCallInitializesOnceAndForwardsNotifications() async throws {
        let agent = ScriptedMCPAgent(
            result: ["exitCode": 0, "truncated": false],
            notifications: [("ada/stdout", Data("hi".utf8)),
                            ("ada/stderr", Data("err".utf8))])
        let (clientTr, agentSession) = await startAgent(agent)
        let router = MachineRouter(relay: FakeOpening(transport: clientTr),
                                   idleTimeout: .seconds(60))
        let out = OutputAccumulator()

        let result = try await router.call(
            machine: "m", token: UUID(), tool: "exec",
            arguments: Data(#"{"command":"echo"}"#.utf8),
            onOutput: { stream, data in out.append(stream, data) })

        XCTAssertTrue(String(decoding: result, as: UTF8.self).contains("exitCode"))
        XCTAssertEqual(out.stdoutText, "hi")
        XCTAssertEqual(out.stderrText, "err")
        XCTAssertEqual(agent.receivedMethods.filter { $0 == "initialize" }.count, 1,
                       "同一会话只应 initialize 一次")
        XCTAssertEqual(agent.toolCallIDs.count, 1)

        let statuses = await router.statuses(machines: ["m"])
        XCTAssertEqual(statuses.first?.state, .online)
        XCTAssertEqual(statuses.first?.channels, 1)

        await router.shutdown()
        await agentSession.close()
    }

    func testConcurrentCallsAreSerialized() async throws {
        let agent = ScriptedMCPAgent(callDelay: .milliseconds(150))
        let (clientTr, agentSession) = await startAgent(agent)
        let router = MachineRouter(relay: FakeOpening(transport: clientTr),
                                   idleTimeout: .seconds(60))

        async let first = router.call(
            machine: "m", token: UUID(), tool: "exec",
            arguments: Data(#"{"command":"echo"}"#.utf8), onOutput: nil)
        async let second = router.call(
            machine: "m", token: UUID(), tool: "exec",
            arguments: Data(#"{"command":"echo"}"#.utf8), onOutput: nil)
        let firstResult = try await first
        let secondResult = try await second

        XCTAssertTrue(String(decoding: firstResult, as: UTF8.self).contains("exitCode"))
        XCTAssertTrue(String(decoding: secondResult, as: UTF8.self).contains("exitCode"))
        XCTAssertFalse(agent.sawOverlappingToolCalls, "并发调用应由会话串行化")
        XCTAssertEqual(agent.toolCallIDs.count, 2)
        XCTAssertEqual(Set(agent.toolCallIDs).count, 2, "两次调用应使用不同请求 ID")

        let statuses = await router.statuses(machines: ["m"])
        XCTAssertEqual(statuses.first?.state, .online)
        XCTAssertEqual(statuses.first?.channels, 1, "同一机器只应保持一个会话")

        await router.shutdown()
        await agentSession.close()
    }

    func testCancelForwardsRequestIDOfInFlightCall() async throws {
        let agent = ScriptedMCPAgent(callDelay: .seconds(5))
        let (clientTr, agentSession) = await startAgent(agent)
        let router = MachineRouter(relay: FakeOpening(transport: clientTr),
                                   idleTimeout: .seconds(60))

        let token = UUID()
        let callTask = Task {
            try await router.call(machine: "m", token: token, tool: "exec",
                                  arguments: Data(#"{"command":"sleep 5"}"#.utf8),
                                  onOutput: nil)
        }
        let gotCall = await waitUntil { agent.toolCallIDs.count == 1 }
        XCTAssertTrue(gotCall, "未收到 tools/call")
        let requestID = try XCTUnwrap(agent.toolCallIDs.first)

        await router.cancel(machine: "m", token: token)

        let gotCancel = await waitUntil { agent.cancelledRequestIDs == [requestID] }
        XCTAssertTrue(gotCancel, "取消未转发，实际 \(agent.cancelledRequestIDs)")

        await router.shutdown()
        _ = try? await callTask.value
        await agentSession.close()
    }

    /// 取消一个排队中的调用不得影响当前在途调用：MachineSession 由多个
    /// MCP 客户端共享，旧实现会按“当前请求”转发取消，误杀别人的 exec。
    func testCancelOfQueuedCallDoesNotAbortInFlightCall() async throws {
        let agent = ScriptedMCPAgent(callDelay: .milliseconds(500))
        let (clientTr, agentSession) = await startAgent(agent)
        let router = MachineRouter(relay: SharedSessionOpening(transport: clientTr),
                                   idleTimeout: .seconds(60))

        let firstToken = UUID()
        let secondToken = UUID()
        async let first = router.call(
            machine: "m", token: firstToken, tool: "exec",
            arguments: Data(#"{"command":"echo"}"#.utf8), onOutput: nil)
        let reachedAgent = await waitUntil { agent.toolCallIDs.count == 1 }
        XCTAssertTrue(reachedAgent, "首个调用未到达")
        let second = Task {
            try await router.call(machine: "m", token: secondToken, tool: "exec",
                                  arguments: Data(#"{"command":"echo"}"#.utf8), onOutput: nil)
        }
        try await Task.sleep(for: .milliseconds(100))

        await router.cancel(machine: "m", token: secondToken)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(agent.cancelledRequestIDs.isEmpty,
                      "排队调用的取消被错误转发到了在途调用")

        let firstResult = try await first
        XCTAssertTrue(String(decoding: firstResult, as: UTF8.self).contains("exitCode"))

        do {
            _ = try await second.value
            XCTFail("被取消的排队调用不应执行")
        } catch is CancellationError {
            // 预期：排队期间被取消，acquire 后直接放弃。
        }

        let statuses = await router.statuses(machines: ["m"])
        XCTAssertEqual(statuses.first?.state, .online, "取消不能改变机器的在线状态")
        XCTAssertEqual(statuses.first?.channels, 1, "取消不能移除共享会话")

        let next = try await router.call(
            machine: "m", token: UUID(), tool: "exec",
            arguments: Data(#"{"command":"echo"}"#.utf8), onOutput: nil)
        XCTAssertTrue(String(decoding: next, as: UTF8.self).contains("exitCode"))
        XCTAssertEqual(agent.receivedMethods.filter { $0 == "initialize" }.count, 1,
                       "后续调用必须复用原会话")

        await router.shutdown()
        await agentSession.close()
    }

    func testTaskCancellationOfInFlightCallDiscardsUnsynchronizedSession() async throws {
        let agent = ScriptedMCPAgent(callDelay: .milliseconds(300))
        let (clientTr, agentSession) = await startAgent(agent)
        let router = MachineRouter(relay: SharedSessionOpening(transport: clientTr))
        addTeardownBlock {
            await router.shutdown()
            await agentSession.close()
        }
        let call = Task {
            try await router.call(machine: "m", token: UUID(), tool: "exec",
                                  arguments: Data(#"{"command":"echo"}"#.utf8), onOutput: nil)
        }
        let received = await waitUntil { agent.toolCallIDs.count == 1 }
        XCTAssertTrue(received)
        call.cancel()
        do {
            _ = try await call.value
            XCTFail("已取消的 Task 不应成功")
        } catch is CancellationError {}

        let statuses = await router.statuses(machines: ["m"])
        XCTAssertEqual(statuses.first?.channels, 0, "未读完响应的会话不能复用")
        _ = try await router.call(machine: "m", token: UUID(), tool: "exec",
                                  arguments: Data(#"{"command":"echo"}"#.utf8), onOutput: nil)
        XCTAssertEqual(agent.receivedMethods.filter { $0 == "initialize" }.count, 2)
    }

    func testUnknownMachineMarksOfflineAndDropsSession() async throws {
        // agent 在 OPEN 到达时立即以 unknownMachine 关闭通道。
        let (clientTr, agentTr) = await PipeTransport.pair()
        let agentSession = Session(transport: agentTr, role: .acceptor) { ch, _ in
            await ch.close(reason: .unknownMachine)
        }
        let router = MachineRouter(relay: FakeOpening(transport: clientTr),
                                   idleTimeout: .seconds(60))

        do {
            _ = try await router.call(machine: "ghost", token: UUID(), tool: "exec",
                                      arguments: Data("{}".utf8), onOutput: nil)
            XCTFail("未知机器调用应失败")
        } catch {
            XCTAssertEqual(error as? MachineSessionError, .unknownMachine)
        }

        let statuses = await router.statuses(machines: ["ghost"])
        XCTAssertEqual(statuses.first?.state, .offline)
        XCTAssertEqual(statuses.first?.channels, 0, "失败的会话应被丢弃")

        await router.shutdown()
        await agentSession.close()
    }

    func testInitializeTimeoutIsBoundedWithUnresponsivePeer() async throws {
        // agent 收到 initialize 后睡 5 秒且不回关：initialize 仍须在超时内失败。
        let agent = ScriptedMCPAgent(initDelay: .seconds(5))
        let (clientTr, agentSession) = await startAgent(agent)
        let channel = try await FakeOpening(transport: clientTr).openExec(machine: "m")
        let session = MachineSession(channel: channel)

        let clock = ContinuousClock()
        let start = clock.now
        do {
            try await session.initialize(timeout: .milliseconds(200))
            XCTFail("initialize 应超时失败")
        } catch {
            XCTAssertEqual(error as? MachineSessionError, .protocolError("initialize 超时"))
        }
        XCTAssertLessThan(clock.now - start, .seconds(1), "initialize 等待必须有界")

        await session.close()
        await agentSession.close()
    }

    func testReapIdleDoesNotReapInFlightCall() async throws {
        // idleTimeout 远小于调用耗时：在途调用期间 reapIdle 不得关闭会话。
        let agent = ScriptedMCPAgent(callDelay: .milliseconds(300))
        let (clientTr, agentSession) = await startAgent(agent)
        let router = MachineRouter(relay: FakeOpening(transport: clientTr),
                                   idleTimeout: .milliseconds(50))

        let callTask = Task {
            try await router.call(machine: "m", token: UUID(), tool: "exec",
                                  arguments: Data(#"{"command":"sleep 1"}"#.utf8),
                                  onOutput: nil)
        }
        let gotCall = await waitUntil { agent.toolCallIDs.count == 1 }
        XCTAssertTrue(gotCall, "未收到 tools/call")

        try await Task.sleep(for: .milliseconds(150))
        await router.reapIdle()

        let during = await router.statuses(machines: ["m"])
        XCTAssertEqual(during.first?.channels, 1, "在途调用期间不得回收会话")

        let result = try await callTask.value
        XCTAssertTrue(String(decoding: result, as: UTF8.self).contains("exitCode"))
        let after = await router.statuses(machines: ["m"])
        XCTAssertEqual(after.first?.state, .online)
        XCTAssertEqual(after.first?.channels, 1)

        await router.shutdown()
        await agentSession.close()
    }

    /// 三台机器各自延迟 ~300ms 完成 initialize：并发探测总耗时须远小于串行
    /// （串行至少 900ms）。
    func testRefreshConcurrentAcrossMachines() async throws {
        let agent = ScriptedMCPAgent(initDelay: .milliseconds(300))
        let (clientTr, agentSession) = await startAgent(agent)
        let router = MachineRouter(relay: SharedSessionOpening(transport: clientTr),
                                   idleTimeout: .seconds(60))

        let clock = ContinuousClock()
        let start = clock.now
        await router.refresh(machines: ["a", "b", "c"])
        let elapsed = clock.now - start

        XCTAssertLessThan(elapsed, .milliseconds(900),
                          "三台机器的探测应并发完成（串行约需 900ms），实际 \(elapsed)")
        XCTAssertEqual(agent.receivedMethods.filter { $0 == "initialize" }.count, 3)
        let statuses = await router.statuses(machines: ["a", "b", "c"])
        XCTAssertTrue(statuses.allSatisfy { $0.state == .online })

        await router.shutdown()
        await agentSession.close()
    }

    /// 重叠的两次 refresh 对同一机器只应打开一次探测通道。
    func testRefreshCoalescesOverlappingCalls() async throws {
        let agent = ScriptedMCPAgent(initDelay: .milliseconds(500))
        let (clientTr, agentSession) = await startAgent(agent)
        let router = MachineRouter(relay: SharedSessionOpening(transport: clientTr),
                                   idleTimeout: .seconds(60))

        async let first = router.refresh(machines: ["m"])
        let arrived = await waitUntil { agent.receivedMethods.contains("initialize") }
        XCTAssertTrue(arrived, "第一次 refresh 的探测未到达 agent")
        async let second = router.refresh(machines: ["m"])
        _ = await first
        _ = await second

        XCTAssertEqual(agent.receivedMethods.filter { $0 == "initialize" }.count, 1,
                       "重叠 refresh 应共享同一探测，只 OPEN 一次")

        await router.shutdown()
        await agentSession.close()
    }

    /// 跨重叠 refresh 的全局探测上限：多次并发 refresh 同一机器集合时，
    /// 去重 + 全局槽位共同把 agent 侧的 initialize 数压在 3 以内，
    /// 且最终状态正确、无死锁。
    func testGlobalProbeCapAcrossOverlappingRefreshes() async throws {
        let agent = ScriptedMCPAgent(initDelay: .milliseconds(300))
        let (clientTr, agentSession) = await startAgent(agent)
        let router = MachineRouter(relay: SharedSessionOpening(transport: clientTr),
                                   idleTimeout: .seconds(60))

        async let first = router.refresh(machines: ["a", "b"])
        async let second = router.refresh(machines: ["a", "b"])
        async let third = router.refresh(machines: ["a", "b"])
        _ = await (first, second, third)

        let initializes = agent.receivedMethods.filter { $0 == "initialize" }.count
        XCTAssertLessThanOrEqual(initializes, 3,
                                 "重叠 refresh 应共享探测且全局并发不超过 3，实际 \(initializes)")
        let statuses = await router.statuses(machines: ["a", "b"])
        XCTAssertTrue(statuses.allSatisfy { $0.state == .online })

        await router.shutdown()
        await agentSession.close()
    }

    /// 探测在飞时经 call 建立会话：迟到的探测失败不得把状态改成 offline。
    func testRefreshDoesNotClobberEstablishedSession() async throws {
        let agent = LateFailingProbeAgent()
        let (clientTr, agentTr) = await PipeTransport.pair()
        let agentSession = Session(transport: agentTr, role: .acceptor) { ch, _ in
            _ = Task { await agent.serve(ch) }
        }
        let router = MachineRouter(relay: SharedSessionOpening(transport: clientTr),
                                   idleTimeout: .seconds(60))

        // 探测在飞：initialize 已被 agent 挂起，500ms 后以 unknownMachine 失败。
        let refreshTask = Task { await router.refresh(machines: ["m"]) }
        let probeArrived = await waitUntil { agent.receivedProbeInitialize }
        XCTAssertTrue(probeArrived, "探测 initialize 未到达 agent")

        // 探测仍在飞时经 call 建立真实会话。
        let result = try await router.call(
            machine: "m", token: UUID(), tool: "exec",
            arguments: Data(#"{"command":"echo"}"#.utf8), onOutput: nil)
        XCTAssertTrue(String(decoding: result, as: UTF8.self).contains("exitCode"))

        await refreshTask.value

        let statuses = await router.statuses(machines: ["m"])
        XCTAssertEqual(statuses.first?.state, .online,
                       "迟到探测失败不得覆盖已建立会话的在线状态")
        XCTAssertEqual(statuses.first?.channels, 1)

        await router.shutdown()
        await agentSession.close()
    }

    /// shutdown 时探测仍在飞：探测随后成功完成也不得复活已被清空的状态。
    func testShutdownDuringProbeDoesNotResurrectState() async throws {
        let agent = ScriptedMCPAgent(initDelay: .milliseconds(300))
        let (clientTr, agentSession) = await startAgent(agent)
        let router = MachineRouter(relay: SharedSessionOpening(transport: clientTr),
                                   idleTimeout: .seconds(60))

        let refreshTask = Task { await router.refresh(machines: ["m"]) }
        let arrived = await waitUntil { agent.receivedMethods.contains("initialize") }
        XCTAssertTrue(arrived, "探测 initialize 未到达 agent")

        // 探测仍在飞（agent 侧延迟 300ms 才回 initialize）时 shutdown。
        await router.shutdown()
        await refreshTask.value

        let statuses = await router.statuses(machines: ["m"])
        XCTAssertEqual(statuses.first?.state, .unknown,
                       "shutdown 后完成的探测不得复活状态")
        XCTAssertEqual(statuses.first?.channels, 0)

        await agentSession.close()
    }

    /// 空闲机器已有会话时，refresh 必须发 MCP ping 验活并复用会话，
    /// 不能把「有会话」直接当成在线，也不该重新 OPEN。
    func testRefreshKeepsIdleSessionOnlineViaPing() async throws {
        let agent = ScriptedMCPAgent()
        let (clientTr, agentSession) = await startAgent(agent)
        let router = MachineRouter(relay: SharedSessionOpening(transport: clientTr),
                                   idleTimeout: .seconds(60))

        _ = try await router.call(machine: "m", token: UUID(), tool: "exec",
                                  arguments: Data(#"{"command":"echo"}"#.utf8),
                                  onOutput: nil)
        await router.refresh(machines: ["m"])

        let after = await router.statuses(machines: ["m"])
        XCTAssertEqual(after.first?.state, .online)
        XCTAssertEqual(after.first?.channels, 1, "刷新应复用已有会话")
        XCTAssertTrue(agent.receivedMethods.contains("ping"), "空闲会话应通过 MCP ping 验活")

        await router.shutdown()
        await agentSession.close()
    }

    /// ping 失败后必须丢弃失效会话，并探测一次以区分离线。
    func testRefreshDropsSessionWhenPingFailsAndProbesOffline() async throws {
        let agent = ScriptedMCPAgent(closeOnPing: true)
        let (clientTr, agentSession) = await startAgent(agent)
        let router = MachineRouter(relay: FailingAfterFirstOpen(transport: clientTr),
                                   idleTimeout: .seconds(60))

        _ = try await router.call(machine: "m", token: UUID(), tool: "exec",
                                  arguments: Data(#"{"command":"echo"}"#.utf8),
                                  onOutput: nil)
        await router.refresh(machines: ["m"])

        let after = await router.statuses(machines: ["m"])
        XCTAssertEqual(after.first?.state, .offline, "ping 失败且探测被拒应判离线")
        XCTAssertEqual(after.first?.channels, 0, "失效会话必须被移除")
        XCTAssertTrue(agent.receivedMethods.contains("ping"), "刷新空闲会话应先发 ping")

        await router.shutdown()
        await agentSession.close()
    }

    /// 回收空闲会话只释放资源，不得把「在线」降级成「未知」。
    func testReapIdleKeepsOnlineState() async throws {
        let agent = ScriptedMCPAgent()
        let (clientTr, agentSession) = await startAgent(agent)
        let router = MachineRouter(relay: FakeOpening(transport: clientTr),
                                   idleTimeout: .milliseconds(50))

        _ = try await router.call(machine: "m", token: UUID(), tool: "exec",
                                  arguments: Data(#"{"command":"echo"}"#.utf8),
                                  onOutput: nil)
        try await Task.sleep(for: .milliseconds(100))
        await router.reapIdle()

        let after = await router.statuses(machines: ["m"])
        XCTAssertEqual(after.first?.state, .online, "回收空闲会话不得把在线降为未知")
        XCTAssertEqual(after.first?.channels, 0)

        await router.shutdown()
        await agentSession.close()
    }
}
