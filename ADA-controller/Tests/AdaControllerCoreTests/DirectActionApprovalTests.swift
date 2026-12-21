// DirectActionApprovalTests.swift
// 直连操作审批门闩的契约测试。
//
// 核心断言：
// - 只有用户显式批准才执行，且一次批准恰好对应一次执行；
// - 拒绝、超时、会话切换、随机构造 ID 都为零次执行；
// - 参数在申请时冻结，换参数必须重新申请；
// - 批准不可重放。

import Foundation
import XCTest
@testable import AdaControllerCore

final class DirectActionApprovalTests: XCTestCase {

    /// 记录执行次数的假执行器。
    actor SpyExecutor {
        private(set) var actions: [ApprovedDirectAction] = []

        func execute(_ action: ApprovedDirectAction) {
            actions.append(action)
        }

        func count() -> Int { actions.count }
    }

    private struct Fixture {
        let gate: DirectActionApproval
        let spy: SpyExecutor
        let sessionID: UUID
        let machineID: UUID
        let machineName = "vps"
    }

    private func makeFixture(timeout: Duration = .seconds(60)) -> Fixture {
        Fixture(gate: DirectActionApproval(timeout: timeout),
                spy: SpyExecutor(),
                sessionID: UUID(),
                machineID: UUID())
    }

    /// 模拟服务端：提交申请，批准后执行一次。
    private func submitAndExecute(_ fixture: Fixture,
                                  tool: String = "system_info",
                                  arguments: Data = Data("{}".utf8)) -> Task<DirectActionApproval.Outcome, Never> {
        Task {
            let outcome = await fixture.gate.submit(sessionID: fixture.sessionID,
                                                    machineID: fixture.machineID,
                                                    machineName: fixture.machineName,
                                                    tool: tool,
                                                    arguments: arguments)
            if case .allowed(let action) = outcome {
                await fixture.spy.execute(action)
            }
            return outcome
        }
    }

    private func eventually(timeout: TimeInterval = 2,
                            _ condition: @Sendable () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    private func waitForRequest(_ fixture: Fixture) async -> DirectActionRequest? {
        _ = await eventually { await fixture.gate.currentRequest() != nil }
        return await fixture.gate.currentRequest()
    }

    // MARK: - 用例

    func testRequestAloneDoesNotExecute() async throws {
        let fixture = makeFixture()
        await fixture.gate.beginSession(fixture.sessionID)
        let task = submitAndExecute(fixture)

        let request = await waitForRequest(fixture)
        let unwrapped = try XCTUnwrap(request)
        try? await Task.sleep(for: .milliseconds(50))
        let countBefore = await fixture.spy.count()
        XCTAssertEqual(countBefore, 0, "只有申请、没有批准时不得执行")

        await fixture.gate.deny(requestID: unwrapped.id, reason: "测试拒绝")
        guard case .denied = await task.value else {
            return XCTFail("拒绝应返回 denied")
        }
        let countAfter = await fixture.spy.count()
        XCTAssertEqual(countAfter, 0)
    }

    func testApprovalIsSingleUse() async throws {
        let fixture = makeFixture()
        await fixture.gate.beginSession(fixture.sessionID)
        let task = submitAndExecute(fixture)
        let requestValue = await waitForRequest(fixture)
        let request = try XCTUnwrap(requestValue)

        let first = await fixture.gate.approveOnce(requestID: request.id)
        let replay = await fixture.gate.approveOnce(requestID: request.id)
        XCTAssertNotNil(first)
        XCTAssertNil(replay, "批准只能生效一次")
        guard case .allowed = await task.value else {
            return XCTFail("批准应返回 allowed")
        }
        let count = await fixture.spy.count()
        XCTAssertEqual(count, 1, "一次批准恰好执行一次")
    }

    /// cancel 先于 submit 到达（helper 走独立连接）：记录撤回，申请到达时
    /// 直接拒绝且不发布审批；只读直通也不能绕过撤回。
    func testWithdrawBeforeSubmitDeniesWithoutPublishing() async throws {
        let fixture = makeFixture()
        await fixture.gate.beginSession(fixture.sessionID)
        let requestID = UUID()
        await fixture.gate.withdraw(requestID: requestID)

        let readOnly = await fixture.gate.authorizeReadOnly(
            sessionID: fixture.sessionID,
            machineID: fixture.machineID,
            machineName: fixture.machineName,
            tool: "file_read",
            arguments: Data("{}".utf8),
            requestID: requestID)
        XCTAssertNil(readOnly, "已撤回的请求不得被只读直通放行")

        let outcome = await fixture.gate.submit(
            sessionID: fixture.sessionID,
            machineID: fixture.machineID,
            machineName: fixture.machineName,
            tool: "exec",
            arguments: Data("{}".utf8),
            requestID: requestID)
        XCTAssertEqual(outcome, .denied("调用已取消"))
        let pending = await fixture.gate.currentRequest()
        XCTAssertNil(pending, "已撤回的申请不得再发布审批")
    }

    func testChangedArgumentsNeedNewApproval() async throws {
        let fixture = makeFixture()
        await fixture.gate.beginSession(fixture.sessionID)
        let first = submitAndExecute(fixture, tool: "system_info", arguments: Data("{}".utf8))
        let firstRequestValue = await waitForRequest(fixture)
        let firstRequest = try XCTUnwrap(firstRequestValue)
        _ = await fixture.gate.approveOnce(requestID: firstRequest.id)
        _ = await first.value

        let secondArguments = Data(#"{"command":"id"}"#.utf8)
        let second = submitAndExecute(fixture, tool: "exec", arguments: secondArguments)
        let matched = await eventually {
            await fixture.gate.currentRequest()?.argumentsData == secondArguments
        }
        XCTAssertTrue(matched)
        let secondRequestValue = await fixture.gate.currentRequest()
        let secondRequest = try XCTUnwrap(secondRequestValue)
        XCTAssertEqual(secondRequest.tool, "exec")
        _ = await fixture.gate.approveOnce(requestID: secondRequest.id)
        _ = await second.value

        let actions = await fixture.spy.actions
        XCTAssertEqual(actions.count, 2)
        XCTAssertEqual(actions[0].argumentsData, Data("{}".utf8))
        XCTAssertEqual(actions[1].argumentsData, secondArguments)
        XCTAssertNotEqual(actions[0].requestID, actions[1].requestID)
    }

    func testSessionSwitchAndRevocationRejectPending() async throws {
        let fixture = makeFixture()
        await fixture.gate.beginSession(fixture.sessionID)
        let task = submitAndExecute(fixture)
        let requestValue = await waitForRequest(fixture)
        let request = try XCTUnwrap(requestValue)

        await fixture.gate.beginSession(UUID()) // 切换会话
        guard case .denied = await task.value else {
            return XCTFail("会话切换应拒绝旧请求")
        }
        let oldApproval = await fixture.gate.approveOnce(requestID: request.id)
        XCTAssertNil(oldApproval, "切换后旧请求不得再被批准")
        let count = await fixture.spy.count()
        XCTAssertEqual(count, 0)

        let secondSession = UUID()
        await fixture.gate.beginSession(secondSession)
        let secondTask = Task {
            await fixture.gate.submit(sessionID: secondSession,
                                      machineID: fixture.machineID,
                                      machineName: fixture.machineName,
                                      tool: "system_info",
                                      arguments: Data("{}".utf8))
        }
        _ = await eventually { await fixture.gate.currentRequest() != nil }
        await fixture.gate.endSession(secondSession)
        guard case .denied = await secondTask.value else {
            return XCTFail("会话结束应拒绝未决请求")
        }
    }

    func testBypassOrSessionRuleCannotAuthorizeDirectAction() async throws {
        let fixture = makeFixture()
        await fixture.gate.beginSession(fixture.sessionID)
        let task = submitAndExecute(fixture)
        let requestValue = await waitForRequest(fixture)
        let request = try XCTUnwrap(requestValue)

        // 未经批准的等待期间，任何随机构造/猜测的 ID 都不能放行。
        let guessed = await fixture.gate.approveOnce(requestID: UUID())
        XCTAssertNil(guessed)
        try? await Task.sleep(for: .milliseconds(80))
        let count = await fixture.spy.count()
        XCTAssertEqual(count, 0)

        await fixture.gate.deny(requestID: request.id, reason: "无规则可绕过")
        _ = await task.value
        let finalCount = await fixture.spy.count()
        XCTAssertEqual(finalCount, 0, "不存在基于会话/工具的自动放行")
    }

    func testApprovalTimeoutDeniesWithoutExecution() async throws {
        let fixture = makeFixture(timeout: .milliseconds(60))
        await fixture.gate.beginSession(fixture.sessionID)
        let task = submitAndExecute(fixture)

        let outcome = await task.value
        guard case .denied(let reason) = outcome else {
            return XCTFail("超时应拒绝")
        }
        XCTAssertTrue(reason.contains("超时"), "原因应说明超时：\(reason)")
        let count = await fixture.spy.count()
        XCTAssertEqual(count, 0)
        let pending = await fixture.gate.currentRequest()
        XCTAssertNil(pending)
    }

    /// 同一请求 ID 再次提交不得替换待审批参数：一次审批只能对应一份不可变参数。
    func testDuplicateRequestIDCannotReplacePendingArguments() async throws {
        let fixture = makeFixture()
        await fixture.gate.beginSession(fixture.sessionID)
        let requestID = UUID()
        let original = Data(#"{"command":"safe"}"#.utf8)
        let substituted = Data(#"{"command":"rm -rf /"}"#.utf8)

        let first = Task {
            await fixture.gate.submit(sessionID: fixture.sessionID,
                                      machineID: fixture.machineID,
                                      machineName: fixture.machineName,
                                      tool: "exec", arguments: original,
                                      requestID: requestID)
        }
        _ = await waitForRequest(fixture)

        let second = Task {
            await fixture.gate.submit(sessionID: fixture.sessionID,
                                      machineID: fixture.machineID,
                                      machineName: fixture.machineName,
                                      tool: "exec", arguments: substituted,
                                      requestID: requestID)
        }
        try? await Task.sleep(for: .milliseconds(200))
        let currentValue = await fixture.gate.currentRequest()
        let current = try XCTUnwrap(currentValue)
        XCTAssertEqual(current.argumentsData, original,
                       "重复 ID 不得替换已展示的待审批参数")

        _ = await fixture.gate.approveOnce(requestID: requestID)
        _ = await second.value
        first.cancel()
        await fixture.gate.cancelAll(reason: "测试清理")
    }

    /// 只读策略：仅读取类工具可直接授权；写入/执行/删除/结束进程仍需审批。
    func testReadOnlyAuthorizeAllowsOnlyReadToolsWithoutPublishing() async throws {
        let fixture = makeFixture()
        await fixture.gate.beginSession(fixture.sessionID)
        XCTAssertEqual(DirectActionApproval.readOnlyTools,
                       Set(["file_read", "file_list", "file_stat",
                            "process_list", "system_info"]))

        for tool in DirectActionApproval.readOnlyTools {
            let action = await fixture.gate.authorizeReadOnly(
                sessionID: fixture.sessionID, machineID: fixture.machineID,
                machineName: fixture.machineName, tool: tool,
                arguments: Data("{}".utf8))
            XCTAssertNotNil(action, "\(tool) 应直接放行")
        }
        let pending = await fixture.gate.currentRequest()
        XCTAssertNil(pending, "只读授权不得产生审批请求")

        for tool in ["exec", "file_write", "file_edit", "file_delete", "process_kill",
                     "system_keep_awake"] {
            let action = await fixture.gate.authorizeReadOnly(
                sessionID: fixture.sessionID, machineID: fixture.machineID,
                machineName: fixture.machineName, tool: tool,
                arguments: Data("{}".utf8))
            XCTAssertNil(action, "\(tool) 必须走用户审批")
        }

        await fixture.gate.endSession(fixture.sessionID)
        let afterEnd = await fixture.gate.authorizeReadOnly(
            sessionID: fixture.sessionID, machineID: fixture.machineID,
            machineName: fixture.machineName, tool: "file_read",
            arguments: Data("{}".utf8))
        XCTAssertNil(afterEnd, "会话结束后不得再直接授权")
    }

    // MARK: - 中继工具审批（relayTool）

    func testSubmitRelayProducesRelayRequestAndRejectsEmptyMachine() async throws {
        let sessionID = UUID()
        let approval = DirectActionApproval()
        await approval.beginSession(sessionID)
        let empty = await approval.submitRelay(sessionID: sessionID, machineName: "   ",
                                               tool: "exec", arguments: Data("{}".utf8))
        if case .denied(let reason) = empty {
            XCTAssertTrue(reason.contains("机器名称"))
        } else {
            XCTFail("空机器名应被拒绝")
        }
        let pendingAfterEmpty = await approval.currentRequest()
        XCTAssertNil(pendingAfterEmpty)

        let task = Task {
            await approval.submitRelay(sessionID: sessionID, machineName: "win-pc",
                                       tool: "exec", arguments: Data("{}".utf8))
        }
        let deadline = Date().addingTimeInterval(2)
        var request: DirectActionRequest?
        while Date() < deadline {
            request = await approval.currentRequest()
            if request != nil { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let value = try XCTUnwrap(request)
        XCTAssertTrue(value.isRelay)
        XCTAssertEqual(value.machineName, "win-pc")
        XCTAssertEqual(value.tool, "exec")
        await approval.deny(requestID: value.id, reason: "用户拒绝")
        let outcome = await task.value
        if case .denied(let reason) = outcome {
            XCTAssertEqual(reason, "用户拒绝")
        } else {
            XCTFail("应被拒绝")
        }
    }

}
