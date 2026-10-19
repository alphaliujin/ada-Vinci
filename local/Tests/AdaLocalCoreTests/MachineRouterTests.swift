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
        let router = MachineRouter(relay: FakeOpening(transport: clientTr),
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

        await router.shutdown()
        await agentSession.close()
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
}
