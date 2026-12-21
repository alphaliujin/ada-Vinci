// PermissionCoordinatorTests.swift
// PermissionCoordinator 的契约测试（设计文档 §6.7 权限编排）。
//
// 覆盖：
// - ask 发布为当前 pending，allowOnce 解决后清空；
// - 「本会话总是允许」对同工具直接放行且不发布，resetSessionRules 后重新需要确认；
// - 拒绝返回精确文案「用户拒绝」；
// - 超时（30ms）fail closed：返回「权限确认超时」并清空 pending，迟到 resolve 返回 false；
// - 多个 ask 串行：一次只发布一个，updates 序列为 nil → A → B → nil；
// - 撤回路径（cancel / cancelAll）以「权限请求已撤回」拒绝，绝不挂起；
// - 多个订阅者都能收到更新。
//
// 所有可能永久挂起的等待都套 withTimeout，实现有缺陷时测试会失败而不是卡死。

import Foundation
import XCTest
@testable import AdaControllerCore

/// 收集 updates 流中每个值的请求 id（nil 表示当前无待确认请求）。
private actor StreamCollector {
    private(set) var ids: [String?] = []

    /// 追加一个流值。
    func append(_ id: String?) {
        ids.append(id)
    }

    /// 已收到的值数量（用于有界等待）。
    func count() -> Int {
        ids.count
    }
}

final class PermissionCoordinatorTests: XCTestCase {

    /// 固定时间：请求比较不依赖当前时钟。
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    /// 构造一个权限请求；默认工具为 Bash。
    private func makeRequest(id: String, tool: String = "Bash") -> PermissionRequest {
        PermissionRequest(id: id,
                          toolName: tool,
                          inputJSON: #"{"command":"ls"}"#,
                          toolUseID: "toolu_\(id)",
                          requestedAt: now)
    }

    /// 等待 coordinator 发布指定 id 的 pending 请求（有界轮询，失败返回 false）。
    private func waitForPending(_ id: String,
                                in coordinator: PermissionCoordinator) async -> Bool {
        await waitUntil { await coordinator.pending()?.id == id }
    }

    // MARK: - 基础决定

    /// ask 后请求成为当前 pending；allowOnce 解决后返回对应决定并清空。
    func testAskPublishesPendingAndAllowOnceResolves() async throws {
        let coordinator = PermissionCoordinator(timeout: 5)
        let request = makeRequest(id: "req-1")

        let askTask = Task { await coordinator.ask(request) }
        let published = await waitForPending("req-1", in: coordinator)
        XCTAssertTrue(published, "ask 后应把请求发布为 pending")

        let pending = await coordinator.pending()
        XCTAssertEqual(pending, request, "pending 应原样返回请求")

        let resolved = await coordinator.resolve(requestID: "req-1", choice: .allowOnce)
        XCTAssertTrue(resolved, "解决存在的请求应返回 true")

        let decision = try await withTimeout { await askTask.value }
        XCTAssertEqual(decision, PermissionDecision(choice: .allowOnce))

        let cleared = await coordinator.pending()
        XCTAssertNil(cleared, "解决后应清空 pending")
    }

    /// allowSession 记录工具规则：同工具后续 ask 直接返回 allowSession 且不发布；
    /// 不同工具不受影响；resetSessionRules 清空规则后同工具重新需要确认。
    func testAllowSessionAutoResolvesSameToolWithoutPublishing() async throws {
        let coordinator = PermissionCoordinator(timeout: 5)

        let firstRequest = makeRequest(id: "req-1", tool: "Bash")
        let firstTask = Task { await coordinator.ask(firstRequest) }
        let published = await waitForPending("req-1", in: coordinator)
        XCTAssertTrue(published)

        let resolved = await coordinator.resolve(requestID: "req-1", choice: .allowSession)
        XCTAssertTrue(resolved)
        let firstDecision = try await withTimeout { await firstTask.value }
        XCTAssertEqual(firstDecision, PermissionDecision(choice: .allowSession))

        // 同工具的第二次请求：命中会话规则，立即允许且不发布。
        // 用 withTimeout 包裹，实现若错误地挂起等待会失败而不是卡死。
        let secondRequest = makeRequest(id: "req-2", tool: "Bash")
        let second = try await withTimeout {
            await coordinator.ask(secondRequest)
        }
        XCTAssertEqual(second, PermissionDecision(choice: .allowSession))
        let pendingAfterSecond = await coordinator.pending()
        XCTAssertNil(pendingAfterSecond, "命中会话规则时不应发布 pending")

        // 不同工具不受规则影响：正常发布并等待确认。
        let thirdRequest = makeRequest(id: "req-3", tool: "Read")
        let thirdTask = Task { await coordinator.ask(thirdRequest) }
        let thirdPublished = await waitForPending("req-3", in: coordinator)
        XCTAssertTrue(thirdPublished)
        let thirdResolved = await coordinator.resolve(requestID: "req-3", choice: .deny)
        XCTAssertTrue(thirdResolved)
        let thirdDecision = try await withTimeout { await thirdTask.value }
        XCTAssertEqual(thirdDecision, PermissionDecision(choice: .deny, message: "用户拒绝"))
    }

    func testAllowSessionRuleKeySeparatesDifferentInputs() async throws {
        let coordinator = PermissionCoordinator(timeout: 5)
        let rule = "execute|{\"command\":\"ls\"}"
        let otherRule = "execute|{\"command\":\"rm -rf /\"}"

        let first = PermissionRequest(id: "req-1", toolName: "Hermes 工具",
                                      inputJSON: "{}", toolUseID: nil,
                                      requestedAt: now, allowRuleKey: rule)
        let firstTask = Task { await coordinator.ask(first) }
        let published = await waitForPending("req-1", in: coordinator)
        XCTAssertTrue(published)
        let resolved = await coordinator.resolve(requestID: "req-1", choice: .allowSession)
        XCTAssertTrue(resolved)
        let firstDecision = try await withTimeout { await firstTask.value }
        XCTAssertEqual(firstDecision, PermissionDecision(choice: .allowSession))

        let same = PermissionRequest(id: "req-2", toolName: "Hermes 工具",
                                     inputJSON: "{}", toolUseID: nil,
                                     requestedAt: now, allowRuleKey: rule)
        let sameDecision = try await withTimeout { await coordinator.ask(same) }
        XCTAssertEqual(sameDecision, PermissionDecision(choice: .allowSession))

        // 相同 toolName 但 allowRuleKey（参数签名）不同：不得自动放行。
        let dangerous = PermissionRequest(id: "req-3", toolName: "Hermes 工具",
                                          inputJSON: "{}", toolUseID: nil,
                                          requestedAt: now, allowRuleKey: otherRule)
        let dangerTask = Task { await coordinator.ask(dangerous) }
        let dangerPublished = await waitForPending("req-3", in: coordinator)
        XCTAssertTrue(dangerPublished, "不同 allowRuleKey 不应沿用会话允许规则")
        let dangerResolved = await coordinator.resolve(requestID: "req-3", choice: .deny)
        XCTAssertTrue(dangerResolved)
        let dangerDecision = try await withTimeout { await dangerTask.value }
        XCTAssertEqual(dangerDecision, PermissionDecision(choice: .deny, message: "用户拒绝"))
    }

    /// resetSessionRules 清空「本会话总是允许」规则：同工具重新走询问流程。
    func testResetSessionRulesClearsRememberedTools() async throws {
        let coordinator = PermissionCoordinator(timeout: 5)

        let firstRequest = makeRequest(id: "req-1", tool: "Bash")
        let firstTask = Task { await coordinator.ask(firstRequest) }
        let published = await waitForPending("req-1", in: coordinator)
        XCTAssertTrue(published)
        let firstResolved = await coordinator.resolve(requestID: "req-1", choice: .allowSession)
        XCTAssertTrue(firstResolved)
        _ = try await withTimeout { await firstTask.value }

        await coordinator.resetSessionRules()

        // 规则清空后，同工具必须重新发布并等待用户决定。
        let secondRequest = makeRequest(id: "req-2", tool: "Bash")
        let secondTask = Task { await coordinator.ask(secondRequest) }
        let republished = await waitForPending("req-2", in: coordinator)
        XCTAssertTrue(republished, "resetSessionRules 后同工具应重新询问")
        let secondResolved = await coordinator.resolve(requestID: "req-2", choice: .allowOnce)
        XCTAssertTrue(secondResolved)
        let secondDecision = try await withTimeout { await secondTask.value }
        XCTAssertEqual(secondDecision, PermissionDecision(choice: .allowOnce))
    }

    /// 用户拒绝：返回精确文案「用户拒绝」。
    func testDenyReturnsDenyMessage() async throws {
        let coordinator = PermissionCoordinator(timeout: 5)
        let request = makeRequest(id: "req-1")

        let askTask = Task { await coordinator.ask(request) }
        let published = await waitForPending("req-1", in: coordinator)
        XCTAssertTrue(published)

        let resolved = await coordinator.resolve(requestID: "req-1", choice: .deny)
        XCTAssertTrue(resolved)

        let decision = try await withTimeout { await askTask.value }
        XCTAssertEqual(decision, PermissionDecision(choice: .deny, message: "用户拒绝"))
    }

    // MARK: - 超时与撤回（fail closed）

    /// 超时（30ms）fail closed：拒绝并清空 pending；迟到的 resolve 返回 false。
    func testTimeoutDeniesAndClearsPending() async throws {
        let coordinator = PermissionCoordinator(timeout: 0.03)
        let request = makeRequest(id: "req-timeout")

        let decision = try await withTimeout(.seconds(2)) {
            await coordinator.ask(request)
        }
        XCTAssertEqual(decision, PermissionDecision(choice: .deny, message: "权限确认超时"))

        let cleared = await coordinator.pending()
        XCTAssertNil(cleared, "超时后应清空 pending")

        let lateResolve = await coordinator.resolve(requestID: "req-timeout", choice: .allowOnce)
        XCTAssertFalse(lateResolve, "超时后请求已不存在，resolve 应返回 false")
    }

    /// cancel（对应 CLI 的 control_cancel_request）以「权限请求已撤回」恢复 ask，
    /// 并清空 pending；撤回不存在的 id 是安全空操作。
    func testCancelResumesAskWithWithdrawnMessage() async throws {
        let coordinator = PermissionCoordinator(timeout: 5)
        let request = makeRequest(id: "req-1")

        let askTask = Task { await coordinator.ask(request) }
        let published = await waitForPending("req-1", in: coordinator)
        XCTAssertTrue(published)

        await coordinator.cancel("req-1")
        let decision = try await withTimeout { await askTask.value }
        XCTAssertEqual(decision, PermissionDecision(choice: .deny, message: "权限请求已撤回"))

        let cleared = await coordinator.pending()
        XCTAssertNil(cleared, "撤回后应清空 pending")

        // 撤回不存在的 id：不崩溃、不改变状态。
        await coordinator.cancel("req-missing")
        let stillCleared = await coordinator.pending()
        XCTAssertNil(stillCleared)
    }

    /// cancelAll 把活动与排队中的请求全部以「权限请求已撤回」拒绝，不留悬挂的 ask。
    /// CLI 的 control_cancel_request 先于询问任务到达：ask 应直接返回拒绝，
    /// 不发布权限 sheet；撤回记录被消费后同 id 才会重新按正常请求处理。
    func testCancelBeforeAskSuppressesPublishing() async throws {
        let coordinator = PermissionCoordinator(timeout: 5)
        await coordinator.cancel("req-early")

        let request = makeRequest(id: "req-early")
        let decision = try await withTimeout {
            await coordinator.ask(request)
        }
        XCTAssertEqual(decision,
                       PermissionDecision(choice: .deny, message: "权限请求已撤回"))
        let pending = await coordinator.pending()
        XCTAssertNil(pending, "已撤回的请求不得发布到 UI")
    }

    func testCancelAllDeniesQueuedAndActive() async throws {
        let coordinator = PermissionCoordinator(timeout: 5)

        let requestA = makeRequest(id: "req-a", tool: "Bash")
        let requestB = makeRequest(id: "req-b", tool: "Read")
        let taskA = Task { await coordinator.ask(requestA) }
        let publishedA = await waitForPending("req-a", in: coordinator)
        XCTAssertTrue(publishedA)

        let taskB = Task { await coordinator.ask(requestB) }
        // 给 B 一点时间入队（B 不会成为 pending，只能通过超时行为间接验证）。
        try await Task.sleep(for: .milliseconds(50))

        await coordinator.cancelAll()

        let decisionA = try await withTimeout { await taskA.value }
        let decisionB = try await withTimeout { await taskB.value }
        XCTAssertEqual(decisionA, PermissionDecision(choice: .deny, message: "权限请求已撤回"))
        XCTAssertEqual(decisionB, PermissionDecision(choice: .deny, message: "权限请求已撤回"))

        let cleared = await coordinator.pending()
        XCTAssertNil(cleared, "cancelAll 后应清空 pending")
    }

    // MARK: - 串行化与订阅

    /// 两个请求串行：A 未解决时 B 只是排队，A 解决后才发布 B；
    /// updates 序列为 nil（订阅初始）→ A → B → nil（全部清空）。
    func testSecondAskWaitsForFirstAndIsSerialized() async throws {
        let coordinator = PermissionCoordinator(timeout: 5)
        let collector = StreamCollector()
        let stream = await coordinator.updates()
        let collectTask = Task {
            for await value in stream {
                await collector.append(value?.id)
            }
        }
        defer { collectTask.cancel() }

        // 订阅即收到当前值：没有 pending 时为 nil。
        let gotInitial = await waitUntil { await collector.count() >= 1 }
        XCTAssertTrue(gotInitial)

        let requestA = makeRequest(id: "req-a", tool: "Bash")
        let requestB = makeRequest(id: "req-b", tool: "Read")

        let taskA = Task { await coordinator.ask(requestA) }
        let publishedA = await waitForPending("req-a", in: coordinator)
        XCTAssertTrue(publishedA)
        // 等消费端确实收到 A，避免 bufferingNewest(1) 在断言前丢值。
        let consumedA = await waitUntil { await collector.count() >= 2 }
        XCTAssertTrue(consumedA)

        let taskB = Task { await coordinator.ask(requestB) }
        // B 已发起，但 A 仍是唯一发布的请求（B 在队列中等待）。
        try await Task.sleep(for: .milliseconds(50))
        let stillA = await coordinator.pending()
        XCTAssertEqual(stillA?.id, "req-a", "B 不得抢占 A 的发布位")

        let resolvedA = await coordinator.resolve(requestID: "req-a", choice: .allowOnce)
        XCTAssertTrue(resolvedA)
        let publishedB = await waitForPending("req-b", in: coordinator)
        XCTAssertTrue(publishedB, "A 解决后应发布排队的 B")
        let consumedB = await waitUntil { await collector.count() >= 3 }
        XCTAssertTrue(consumedB)

        let resolvedB = await coordinator.resolve(requestID: "req-b", choice: .deny)
        XCTAssertTrue(resolvedB)
        let cleared = await waitUntil { await collector.count() >= 4 }
        XCTAssertTrue(cleared)

        let decisionA = try await withTimeout { await taskA.value }
        let decisionB = try await withTimeout { await taskB.value }
        XCTAssertEqual(decisionA, PermissionDecision(choice: .allowOnce))
        XCTAssertEqual(decisionB, PermissionDecision(choice: .deny, message: "用户拒绝"))

        let ids = await collector.ids
        XCTAssertEqual(ids, [nil, "req-a", "req-b", nil],
                       "updates 应按发布顺序推送，清空时推送 nil")

        let finalPending = await coordinator.pending()
        XCTAssertNil(finalPending)
    }

    /// 多个订阅者都收到「当前值 + 每次变化」，互不影响。
    func testUpdatesSupportsMultipleSubscribers() async throws {
        let coordinator = PermissionCoordinator(timeout: 5)
        let first = StreamCollector()
        let second = StreamCollector()
        let stream1 = await coordinator.updates()
        let stream2 = await coordinator.updates()
        let task1 = Task {
            for await value in stream1 {
                await first.append(value?.id)
            }
        }
        let task2 = Task {
            for await value in stream2 {
                await second.append(value?.id)
            }
        }
        defer {
            task1.cancel()
            task2.cancel()
        }

        // 两个订阅者都先收到初始 nil。
        let gotInitial = await waitUntil {
            let firstCount = await first.count()
            let secondCount = await second.count()
            return firstCount >= 1 && secondCount >= 1
        }
        XCTAssertTrue(gotInitial)

        let request = makeRequest(id: "req-1")
        let askTask = Task { await coordinator.ask(request) }
        let published = await waitForPending("req-1", in: coordinator)
        XCTAssertTrue(published)
        let gotRequest = await waitUntil {
            let firstCount = await first.count()
            let secondCount = await second.count()
            return firstCount >= 2 && secondCount >= 2
        }
        XCTAssertTrue(gotRequest)

        let resolved = await coordinator.resolve(requestID: "req-1", choice: .allowOnce)
        XCTAssertTrue(resolved)
        _ = try await withTimeout { await askTask.value }
        let gotCleared = await waitUntil {
            let firstCount = await first.count()
            let secondCount = await second.count()
            return firstCount >= 3 && secondCount >= 3
        }
        XCTAssertTrue(gotCleared)

        let firstIDs = await first.ids
        let secondIDs = await second.ids
        XCTAssertEqual(firstIDs, [nil, "req-1", nil])
        XCTAssertEqual(secondIDs, [nil, "req-1", nil])
    }
}
