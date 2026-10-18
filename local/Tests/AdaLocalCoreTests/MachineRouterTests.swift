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
            machine: "m", tool: "exec",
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
            machine: "m", tool: "exec",
            arguments: Data(#"{"command":"echo"}"#.utf8), onOutput: nil)
        async let second = router.call(
            machine: "m", tool: "exec",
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

        let callTask = Task {
            try await router.call(machine: "m", tool: "exec",
                                  arguments: Data(#"{"command":"sleep 5"}"#.utf8),
                                  onOutput: nil)
        }
        let gotCall = await waitUntil { agent.toolCallIDs.count == 1 }
        XCTAssertTrue(gotCall, "未收到 tools/call")
        let requestID = try XCTUnwrap(agent.toolCallIDs.first)

        await router.cancel(machine: "m")

        let gotCancel = await waitUntil { agent.cancelledRequestIDs == [requestID] }
        XCTAssertTrue(gotCancel, "取消未转发，实际 \(agent.cancelledRequestIDs)")

        await router.shutdown()
        _ = try? await callTask.value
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
            _ = try await router.call(machine: "ghost", tool: "exec",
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

    func testInitializeTimeoutIsBounded() async throws {
        // agent 读但不响应 initialize；看到对端 CLOSE 后回关。
        let (clientTr, agentTr) = await PipeTransport.pair()
        let agentSession = Session(transport: agentTr, role: .acceptor) { ch, _ in
            _ = Task {
                while (try? await ch.read()) != nil {}
                await ch.close()
            }
        }
        let channel = try await FakeOpening(transport: clientTr).openExec(machine: "m")
        let session = MachineSession(channel: channel)

        let clock = ContinuousClock()
        let start = clock.now
        do {
            try await session.initialize(timeout: .milliseconds(200))
            XCTFail("initialize 应超时失败")
        } catch {
            XCTAssertEqual(error as? MachineSessionError, .closed)
        }
        XCTAssertLessThan(clock.now - start, .seconds(2), "initialize 等待必须有界")

        await session.close()
        await agentSession.close()
    }
}
