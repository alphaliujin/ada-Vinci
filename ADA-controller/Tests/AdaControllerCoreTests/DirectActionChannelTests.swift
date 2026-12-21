// DirectActionChannelTests.swift
// 本机审批通道的端到端契约测试（真实 Unix domain socket，假执行器）。
//
// 覆盖：
// - 批准后恰好执行一次并把结果回传给 helper；
// - 拒绝时 helper 收到错误且执行器零调用；
// - 取消未决审批；
// - 不在会话绑定内的机器 UUID 直接被拒绝，不产生审批请求。

import Foundation
import XCTest
@testable import AdaControllerCore

final class DirectActionChannelTests: XCTestCase {

    actor FakeExecutor: DirectActionExecuting {
        private(set) var actions: [ApprovedDirectAction] = []
        func execute(_ action: ApprovedDirectAction) async throws -> Data {
            actions.append(action)
            return Data(#"{"os":"linux","arch":"arm64"}"#.utf8)
        }
        func count() -> Int { actions.count }
    }

    /// 已批准执行中阻塞，直到 Task 被取消；用于验证取消能传到执行器。
    actor BlockingExecutor: DirectActionExecuting {
        private(set) var started = false
        private(set) var cancelled = false

        func execute(_ action: ApprovedDirectAction) async throws -> Data {
            started = true
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(10))
            }
            cancelled = true
            throw CancellationError()
        }

        func flags() -> (started: Bool, cancelled: Bool) { (started, cancelled) }
    }

    private struct Fixture {
        let server: DirectActionServer
        let approval: DirectActionApproval
        let executor: FakeExecutor
        let proxy: DirectActionProxy
        let sessionID: UUID
        let machine: DirectMachine
        let socketDirectory: URL
    }

    private func makeFixture(allowed: Bool = true) async throws -> Fixture {
        let directory = URL(fileURLWithPath: "/tmp/ada-ch-\(UUID().uuidString.prefix(8))",
                            isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let socketPath = directory.appendingPathComponent("s.sock").path
        let sessionID = UUID()
        let machine = DirectMachine(name: "vps", host: "vps.example")
        let approval = DirectActionApproval()
        let executor = FakeExecutor()
        let server = DirectActionServer(
            socketPath: socketPath,
            sessionID: sessionID,
            allowedMachines: allowed ? [machine.id] : [],
            machineProvider: { id in id == machine.id ? machine : nil },
            approval: approval,
            executor: executor)
        try await server.start()
        await approval.beginSession(sessionID)
        let proxy = DirectActionProxy(socketPath: socketPath,
                                      machines: [HelperDirectMachine(id: machine.id,
                                                                     name: machine.name)])
        return Fixture(server: server, approval: approval, executor: executor, proxy: proxy,
                       sessionID: sessionID, machine: machine, socketDirectory: directory)
    }

    private struct BlockingFixture {
        let server: DirectActionServer
        let approval: DirectActionApproval
        let executor: BlockingExecutor
        let proxy: DirectActionProxy
        let sessionID: UUID
        let machine: DirectMachine
        let directory: URL
    }

    private func makeBlockingFixture() async throws -> BlockingFixture {
        let directory = URL(fileURLWithPath: "/tmp/ada-ch-\(UUID().uuidString.prefix(8))",
                            isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let socketPath = directory.appendingPathComponent("s.sock").path
        let sessionID = UUID()
        let machine = DirectMachine(name: "vps", host: "vps.example")
        let approval = DirectActionApproval()
        let executor = BlockingExecutor()
        let server = DirectActionServer(
            socketPath: socketPath, sessionID: sessionID,
            allowedMachines: [machine.id],
            machineProvider: { id in id == machine.id ? machine : nil },
            approval: approval, executor: executor)
        try await server.start()
        await approval.beginSession(sessionID)
        let proxy = DirectActionProxy(socketPath: socketPath,
                                      machines: [HelperDirectMachine(id: machine.id,
                                                                     name: machine.name)])
        return BlockingFixture(server: server, approval: approval, executor: executor,
                               proxy: proxy, sessionID: sessionID, machine: machine,
                               directory: directory)
    }

    private func waitUntil(_ condition: @escaping () async -> Bool,
                           timeout: TimeInterval = 2) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    private func waitForRequest(_ approval: DirectActionApproval,
                                timeout: TimeInterval = 3) async -> DirectActionRequest? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let request = await approval.currentRequest() { return request }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await approval.currentRequest()
    }

    private func call(_ fixture: Fixture, token: UUID,
                      tool: String = "exec") -> Task<Data, Error> {
        Task {
            try await fixture.proxy.call(machine: fixture.machine.name, token: token,
                                         tool: tool, arguments: Data("{}".utf8),
                                         onOutput: nil)
        }
    }

    // MARK: - 用例

    func testApprovedCallExecutesOnceAndReturnsResult() async throws {
        let fixture = try await makeFixture()
        let token = UUID()
        let task = call(fixture, token: token)
        let requestValue = await waitForRequest(fixture.approval)
        let request = try XCTUnwrap(requestValue)
        XCTAssertEqual(request.machineID, fixture.machine.id)
        XCTAssertEqual(request.tool, "exec")
        let approved = await fixture.approval.approveOnce(requestID: request.id)
        XCTAssertNotNil(approved)

        let result = try await task.value
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: result) as? [String: Any])
        XCTAssertEqual(object["os"] as? String, "linux")
        let count = await fixture.executor.count()
        XCTAssertEqual(count, 1, "一次批准恰好执行一次")
        await fixture.server.stop()
        await fixture.approval.endSession(fixture.sessionID)
        try? FileManager.default.removeItem(at: fixture.socketDirectory)
    }

    func testDeniedCallReturnsErrorWithoutExecution() async throws {
        let fixture = try await makeFixture()
        let task = call(fixture, token: UUID())
        let requestValue = await waitForRequest(fixture.approval)
        let request = try XCTUnwrap(requestValue)
        await fixture.approval.deny(requestID: request.id, reason: "用户拒绝")

        do {
            _ = try await task.value
            XCTFail("拒绝应让 helper 收到错误")
        } catch let MachineSessionError.toolError(_, message) {
            XCTAssertTrue(message.contains("拒绝"), "错误消息应说明拒绝：\(message)")
        }
        let count = await fixture.executor.count()
        XCTAssertEqual(count, 0)
        await fixture.server.stop()
        await fixture.approval.endSession(fixture.sessionID)
        try? FileManager.default.removeItem(at: fixture.socketDirectory)
    }

    func testCancelDeniesPendingApproval() async throws {
        let fixture = try await makeFixture()
        let token = UUID()
        let task = call(fixture, token: token)
        let pendingValue = await waitForRequest(fixture.approval)
        _ = try XCTUnwrap(pendingValue)

        await fixture.proxy.cancel(machine: fixture.machine.name, token: token)
        do {
            _ = try await task.value
            XCTFail("取消应结束等待")
        } catch {
            // 连接关闭或工具错误均可接受。
        }
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if await fixture.approval.currentRequest() == nil { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let pending = await fixture.approval.currentRequest()
        XCTAssertNil(pending, "取消后不得残留待审批请求")
        let count = await fixture.executor.count()
        XCTAssertEqual(count, 0)
        await fixture.server.stop()
        await fixture.approval.endSession(fixture.sessionID)
        try? FileManager.default.removeItem(at: fixture.socketDirectory)
    }

    /// 已批准、正在执行的长操作也必须能被取消（本地 ssh 终止）。
    func testCancelStopsApprovedExecution() async throws {
        let directory = URL(fileURLWithPath: "/tmp/ada-ch-\(UUID().uuidString.prefix(8))",
                            isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let socketPath = directory.appendingPathComponent("s.sock").path
        let sessionID = UUID()
        let machine = DirectMachine(name: "vps", host: "vps.example")
        let approval = DirectActionApproval()
        let executor = BlockingExecutor()
        let server = DirectActionServer(
            socketPath: socketPath, sessionID: sessionID,
            allowedMachines: [machine.id],
            machineProvider: { id in id == machine.id ? machine : nil },
            approval: approval, executor: executor)
        try await server.start()
        await approval.beginSession(sessionID)
        let proxy = DirectActionProxy(socketPath: socketPath,
                                      machines: [HelperDirectMachine(id: machine.id,
                                                                     name: machine.name)])
        let token = UUID()
        let task = Task {
            try await proxy.call(machine: machine.name, token: token,
                                 tool: "exec", arguments: Data("{}".utf8), onOutput: nil)
        }

        let requestValue = await waitForRequest(approval)
        let request = try XCTUnwrap(requestValue)
        _ = await approval.approveOnce(requestID: request.id)
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if await executor.flags().started { break }
            try? await Task.sleep(for: .milliseconds(10))
        }

        await proxy.cancel(machine: machine.name, token: token)
        let cancelDeadline = Date().addingTimeInterval(2)
        var cancelled = false
        while Date() < cancelDeadline {
            cancelled = await executor.flags().cancelled
            if cancelled { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(cancelled, "取消必须传播到正在执行的直连操作")
        if cancelled {
            do {
                _ = try await task.value
                XCTFail("取消后 helper 应收到错误")
            } catch let MachineSessionError.toolError(_, message) {
                XCTAssertTrue(message.contains("取消"), message)
            }
        } else {
            task.cancel()
        }
        await server.stop()
        await approval.endSession(sessionID)
        try? FileManager.default.removeItem(at: directory)
    }

    /// 取消共享请求中的一个，不得连带取消原始执行。
    func testCancelOfSharedCallDoesNotCancelOriginal() async throws {
        let fixture = try await makeBlockingFixture()
        let firstToken = UUID()
        let secondToken = UUID()
        let first = Task {
            try await fixture.proxy.call(machine: fixture.machine.name, token: firstToken,
                                         tool: "exec", arguments: Data("{}".utf8), onOutput: nil)
        }
        let second = Task {
            try await fixture.proxy.call(machine: fixture.machine.name, token: secondToken,
                                         tool: "exec", arguments: Data("{}".utf8), onOutput: nil)
        }
        let requestValue = await waitForRequest(fixture.approval)
        let request = try XCTUnwrap(requestValue)
        try? await Task.sleep(for: .milliseconds(400)) // 第二个请求命中签名去重
        _ = await fixture.approval.approveOnce(requestID: request.id)
        let started = await waitUntil { await fixture.executor.flags().started }
        XCTAssertTrue(started)

        await fixture.proxy.cancel(machine: fixture.machine.name, token: secondToken)
        try? await Task.sleep(for: .milliseconds(250))
        let afterSecondCancel = await fixture.executor.flags()
        XCTAssertFalse(afterSecondCancel.cancelled, "取消共享请求不应终止原始执行")

        await fixture.proxy.cancel(machine: fixture.machine.name, token: firstToken)
        let cancelled = await waitUntil { await fixture.executor.flags().cancelled }
        XCTAssertTrue(cancelled, "最后一个引用取消后应终止执行")
        _ = try? await first.value
        _ = try? await second.value
        await fixture.server.stop()
        await fixture.approval.endSession(fixture.sessionID)
        try? FileManager.default.removeItem(at: fixture.directory)
    }

    /// 删除直连机器必须终止已经批准、正在执行的 ssh。
    func testInvalidateCancelsExecutingCall() async throws {
        let fixture = try await makeBlockingFixture()
        let token = UUID()
        let task = Task {
            try await fixture.proxy.call(machine: fixture.machine.name, token: token,
                                         tool: "exec", arguments: Data("{}".utf8), onOutput: nil)
        }
        let requestValue = await waitForRequest(fixture.approval)
        let request = try XCTUnwrap(requestValue)
        _ = await fixture.approval.approveOnce(requestID: request.id)
        let started = await waitUntil { await fixture.executor.flags().started }
        XCTAssertTrue(started)

        await fixture.server.invalidate(machineID: fixture.machine.id)
        let cancelled = await waitUntil { await fixture.executor.flags().cancelled }
        XCTAssertTrue(cancelled, "删除机器应终止正在执行的操作")
        _ = try? await task.value
        await fixture.server.stop()
        await fixture.approval.endSession(fixture.sessionID)
        try? FileManager.default.removeItem(at: fixture.directory)
    }

    /// CLI 重试同一操作（或用户重复点击）时，相同目标+工具+参数只应审批一次、执行一次。
    func testIdenticalConcurrentCallsShareOneApprovalAndExecution() async throws {
        let fixture = try await makeFixture()
        let first = call(fixture, token: UUID())
        let second = call(fixture, token: UUID())

        let requestValue = await waitForRequest(fixture.approval)
        let request = try XCTUnwrap(requestValue)
        // 给第二个连接到达并命中签名去重的时间。
        try? await Task.sleep(for: .milliseconds(100))
        let stillOne = await fixture.approval.currentRequest()
        XCTAssertEqual(stillOne?.id, request.id, "相同操作不应生成第二个审批请求")

        _ = await fixture.approval.approveOnce(requestID: request.id)
        let firstResult = try await first.value
        let secondResult = try await second.value
        XCTAssertEqual(firstResult, secondResult, "重复请求应共享同一次执行结果")
        let count = await fixture.executor.count()
        XCTAssertEqual(count, 1, "相同操作只能执行一次")

        await fixture.server.stop()
        await fixture.approval.endSession(fixture.sessionID)
        try? FileManager.default.removeItem(at: fixture.socketDirectory)
    }

    /// 删除机器后，即使会话仍在运行也必须立即拒绝后续申请。
    func testInvalidatedMachineIsRejectedAfterDeletion() async throws {
        let fixture = try await makeFixture()
        let firstToken = UUID()
        let first = call(fixture, token: firstToken)
        let requestValue = await waitForRequest(fixture.approval)
        let request = try XCTUnwrap(requestValue)
        _ = await fixture.approval.approveOnce(requestID: request.id)
        _ = try await first.value

        await fixture.server.invalidate(machineID: fixture.machine.id)

        let second = call(fixture, token: UUID())
        do {
            _ = try await second.value
            XCTFail("删除后必须拒绝")
        } catch let MachineSessionError.toolError(_, message) {
            XCTAssertTrue(message.contains("绑定") || message.contains("删除"),
                          "错误消息应说明机器已删除：\(message)")
        }
        let count = await fixture.executor.count()
        XCTAssertEqual(count, 1, "删除后不得再执行")
        await fixture.server.stop()
        await fixture.approval.endSession(fixture.sessionID)
        try? FileManager.default.removeItem(at: fixture.socketDirectory)
    }

    /// 只读工具直接执行：不产生审批请求，也不等待用户操作。
    func testReadOnlyToolsAutoExecuteWithoutApproval() async throws {
        let fixture = try await makeFixture()
        let readOnly = ["file_read", "file_list", "file_stat", "process_list", "system_info"]
        for tool in readOnly {
            let task = call(fixture, token: UUID(), tool: tool)
            _ = try await task.value
            let pending = await fixture.approval.currentRequest()
            XCTAssertNil(pending, "\(tool) 不应产生审批请求")
        }
        let count = await fixture.executor.count()
        XCTAssertEqual(count, readOnly.count, "每个只读调用都应执行一次")
        await fixture.server.stop()
        await fixture.approval.endSession(fixture.sessionID)
        try? FileManager.default.removeItem(at: fixture.socketDirectory)
    }

    func testMachineOutsideBindingIsRejectedWithoutApproval() async throws {        let fixture = try await makeFixture(allowed: false)
        let task = call(fixture, token: UUID())

        do {
            _ = try await task.value
            XCTFail("越权机器必须被拒绝")
        } catch let MachineSessionError.toolError(_, message) {
            XCTAssertTrue(message.contains("绑定") || message.contains("删除"),
                          "错误消息应说明越权：\(message)")
        }
        try? await Task.sleep(for: .milliseconds(100))
        let pending = await fixture.approval.currentRequest()
        XCTAssertNil(pending, "越权机器不得产生审批请求")
        let count = await fixture.executor.count()
        XCTAssertEqual(count, 0)
        await fixture.server.stop()
        await fixture.approval.endSession(fixture.sessionID)
        try? FileManager.default.removeItem(at: fixture.socketDirectory)
    }

    // MARK: - 中继工具审批（relayTool）

    private actor FakeRelayRouter: MachineRouting {
        private(set) var calls: [(machine: String, tool: String)] = []
        private(set) var cancelled: [String] = []
        func call(machine: String, token: UUID, tool: String, arguments: Data,
                  onOutput: (@Sendable (String, Data) -> Void)?) async throws -> Data {
            calls.append((machine, tool))
            return Data(#"{"relayed":"ok"}"#.utf8)
        }
        func cancel(machine: String, token: UUID) async { cancelled.append(machine) }
        func statuses(machines: [String]) async -> [MachineStatus] { [] }
        func refresh(machines: [String]) async {}
        func reapIdle() async {}
    }

    private struct RelayFixture {
        let server: DirectActionServer
        let approval: DirectActionApproval
        let executor: FakeExecutor
        let relay: FakeRelayRouter
        let router: RelayApprovalRouter
        let sessionID: UUID
        let directory: URL
    }

    private func makeRelayFixture(allowedMachines: [String] = ["win-pc"],
                                  approval: DirectActionApproval = DirectActionApproval()) async throws -> RelayFixture {
        let directory = URL(fileURLWithPath: "/tmp/ada-relay-\(UUID().uuidString.prefix(8))",
                            isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let socketPath = directory.appendingPathComponent("r.sock").path
        let sessionID = UUID()
        let executor = FakeExecutor()
        let relay = FakeRelayRouter()
        let server = DirectActionServer(
            socketPath: socketPath,
            sessionID: sessionID,
            allowedMachines: [],
            machineProvider: { _ in nil },
            approval: approval,
            executor: executor,
            allowedRelayMachines: Set(allowedMachines))
        try await server.start()
        await approval.beginSession(sessionID)
        let router = RelayApprovalRouter(socketPath: socketPath, relay: relay)
        return RelayFixture(server: server, approval: approval, executor: executor,
                            relay: relay, router: router, sessionID: sessionID,
                            directory: directory)
    }

    func testRelayToolRequestApprovedReturnsApprovedTrueAndDoesNotExecute() async throws {
        let fixture = try await makeRelayFixture()
        let token = UUID()
        let task = Task {
            try await fixture.router.call(machine: "win-pc", token: token, tool: "exec",
                                          arguments: Data(#"{"command":"ls"}"#.utf8),
                                          onOutput: nil)
        }
        let pendingRequest = await waitForRequest(fixture.approval)
        let request = try XCTUnwrap(pendingRequest)
        XCTAssertTrue(request.isRelay)
        XCTAssertEqual(request.machineName, "win-pc")
        XCTAssertEqual(request.tool, "exec")
        let approved = await fixture.approval.approveOnce(requestID: request.id)
        XCTAssertNotNil(approved)
        let result = try await task.value
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: result) as? [String: Any])
        XCTAssertEqual(object["relayed"] as? String, "ok")
        let execCount = await fixture.executor.count()
        XCTAssertEqual(execCount, 0, "中继审批不能被 App 执行器执行")
        let calls = await fixture.relay.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.machine, "win-pc")
        await fixture.server.stop()
        await fixture.approval.endSession(fixture.sessionID)
        try? FileManager.default.removeItem(at: fixture.directory)
    }

    func testRelayToolRequestDeniedReturnsErrorWithoutExecution() async throws {
        let fixture = try await makeRelayFixture()
        let task = Task {
            try await fixture.router.call(machine: "win-pc", token: UUID(), tool: "exec",
                                          arguments: Data("{}".utf8), onOutput: nil)
        }
        let pendingRequest = await waitForRequest(fixture.approval)
        let request = try XCTUnwrap(pendingRequest)
        await fixture.approval.deny(requestID: request.id, reason: "用户拒绝")
        do {
            _ = try await task.value
            XCTFail("拒绝应让 helper 收到错误")
        } catch let MachineSessionError.toolError(_, message) {
            XCTAssertTrue(message.contains("拒绝"))
        }
        let calls = await fixture.relay.calls
        XCTAssertEqual(calls.count, 0, "未批准不得触达 relay")
        await fixture.server.stop()
        await fixture.approval.endSession(fixture.sessionID)
        try? FileManager.default.removeItem(at: fixture.directory)
    }

    func testRelayToolRequestForUnboundMachineRejectedWithoutApproval() async throws {
        let fixture = try await makeRelayFixture(allowedMachines: [])
        let task = Task {
            try await fixture.router.call(machine: "win-pc", token: UUID(), tool: "exec",
                                          arguments: Data("{}".utf8), onOutput: nil)
        }
        do {
            _ = try await task.value
            XCTFail("未绑定机器应被拒绝")
        } catch let MachineSessionError.toolError(_, message) {
            XCTAssertTrue(message.contains("不在本会话绑定内"), message)
        }
        let request = await fixture.approval.currentRequest()
        XCTAssertNil(request)
        let calls = await fixture.relay.calls
        XCTAssertEqual(calls.count, 0)
        await fixture.server.stop()
        await fixture.approval.endSession(fixture.sessionID)
        try? FileManager.default.removeItem(at: fixture.directory)
    }

    func testRelayToolRequestTimesOutAsDenied() async throws {
        let approval = DirectActionApproval(timeout: .milliseconds(150))
        let fixture = try await makeRelayFixture(approval: approval)
        let task = Task {
            try await fixture.router.call(machine: "win-pc", token: UUID(), tool: "exec",
                                          arguments: Data("{}".utf8), onOutput: nil)
        }
        do {
            _ = try await task.value
            XCTFail("超时应拒绝")
        } catch let MachineSessionError.toolError(_, message) {
            XCTAssertTrue(message.contains("超时"), message)
        }
        let calls = await fixture.relay.calls
        XCTAssertEqual(calls.count, 0)
        await fixture.server.stop()
        await fixture.approval.endSession(fixture.sessionID)
        try? FileManager.default.removeItem(at: fixture.directory)
    }

    func testRelayApprovalRouterCancelSendsCancelAndForwardsCancel() async throws {
        let fixture = try await makeRelayFixture()
        let token = UUID()
        let task = Task {
            try await fixture.router.call(machine: "win-pc", token: token, tool: "exec",
                                          arguments: Data("{}".utf8), onOutput: nil)
        }
        let pendingRequest = await waitForRequest(fixture.approval)
        let request = try XCTUnwrap(pendingRequest)
        XCTAssertNotNil(request)
        await fixture.router.cancel(machine: "win-pc", token: token)
        do {
            _ = try await task.value
            XCTFail("取消应结束等待")
        } catch {
            // 连接关闭或工具错误均可接受。
        }
        let cancelled = await fixture.relay.cancelled
        XCTAssertEqual(cancelled, ["win-pc"])
        await fixture.server.stop()
        await fixture.approval.endSession(fixture.sessionID)
        try? FileManager.default.removeItem(at: fixture.directory)
    }

}
