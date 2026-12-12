// PermissionCoordinator.swift
// 权限询问的串行协调器：把 CLI 的 can_use_tool 请求编排成一次一个的 UI 询问，
// 并把用户决定（允许一次 / 本会话允许 / 拒绝）交回控制通道（设计文档 §6.7）。
//
// 设计要点：
// - 同一时刻只有一个「活动」权限请求；后续请求按 FIFO 排队，前一个解决后才发布
//   下一个，保证 UI 上永远只有一张权限 sheet；
// - updates() 是 UI 观察用的 AsyncStream：订阅即收到当前活动请求（没有则为 nil），
//   之后每次变化推送新值；缓冲策略 bufferingNewest(1)，支持多个订阅者；
// - fail closed（设计文档 §6.5「fail 行为是拒绝」）：超时、App 撤回、会话结束
//   一律以拒绝收尾，绝不让挂起的 ask 永久等待，也绝不意外放行；
// - .allowSession 记录「本会话总是允许」的工具名，之后同工具请求直接放行且不再
//   发布；会话结束由调用方通过 resetSessionRules() 清空；
// - 全部状态由 actor 串行化；ask 通过 checked continuation 挂起，resolve/cancel/
//   超时任务恰好 resume 一次（先移除再 resume，天然防重复）。等待期间 actor 可
//   重入，其它方法（pending/updates/resolve）照常执行，无死锁；
// - 拒绝文案固定：用户拒绝「用户拒绝」、超时「权限确认超时」、撤回「权限请求已撤回」，
//   控制通道原样回写给 CLI。
//
// 测试可注入短超时（例如 30ms）；生产默认 60 秒。

import Foundation

/// 用户在权限 sheet 中的选择。
public enum PermissionPromptChoice: String, Sendable, Equatable {
    /// 仅本次允许。
    case allowOnce
    /// 本会话内该工具一律允许。
    case allowSession
    /// 拒绝本次调用。
    case deny
}

/// 一次权限询问的最终决定。
///
/// message 仅在拒绝时有意义：用户拒绝为「用户拒绝」、超时为「权限确认超时」、
/// 撤回为「权限请求已撤回」；允许时为 nil。控制通道回写 deny 时优先使用它。
public struct PermissionDecision: Equatable, Sendable {
    /// 用户（或超时/撤回路径）给出的选择。
    public var choice: PermissionPromptChoice
    /// 拒绝原因；允许时为 nil。
    public var message: String?

    public init(choice: PermissionPromptChoice, message: String? = nil) {
        self.choice = choice
        self.message = message
    }
}

/// 权限询问的抽象：生产实现是 PermissionCoordinator，测试可注入桩。
///
/// ControlChannel 只依赖该协议，因此控制通道单测不需要真实 UI。
public protocol PermissionPrompting: Sendable {
    /// 询问一次权限；实现必须 fail closed（超时 / 不可用时返回拒绝）。
    func ask(_ request: PermissionRequest) async -> PermissionDecision
    /// 撤回一个尚未回执的请求（CLI 发来 control_cancel_request 时调用）。
    func cancel(_ requestID: String) async
}

/// 串行的权限询问协调器（actor）：同一时刻只发布一个待确认请求。
public actor PermissionCoordinator: PermissionPrompting {

    /// 单个请求的等待状态：请求本身 + 挂起的 ask 调用续体。
    private struct PendingEntry {
        let request: PermissionRequest
        let continuation: CheckedContinuation<PermissionDecision, Never>
    }

    /// 单个请求的默认等待时长（秒）；到期 fail closed。
    private let timeout: TimeInterval
    /// 当前发布给 UI 的活动请求（同一时刻至多一个）。
    private var active: PendingEntry?
    /// 等待发布的活动请求队列（FIFO）。
    private var queue: [PendingEntry] = []
    /// 本会话「总是允许」的工具名集合；resetSessionRules() 清空。
    private var sessionAllowedTools: Set<String> = []
    /// updates() 的订阅者；key 只用于注销，值用于推送。
    private var subscribers: [UUID: AsyncStream<PermissionRequest?>.Continuation] = [:]
    /// 活动请求的超时任务；请求解决 / 撤回时移除并取消。
    private var timeoutTasks: [String: Task<Void, Never>] = [:]
    /// 已撤回但尚未开始 ask 的请求 id（CLI 的 control_cancel_request 可能
    /// 先于权限询问的处理任务到达）。ask 注册时先消费这里，直接以拒绝返回，
    /// 不发布到 UI；有界 FIFO，丢弃最旧记录只会让迟到请求重新弹出一次。
    private var withdrawnBeforeAsk: [String] = []
    private let maxWithdrawnBeforeAsk = 64

    /// 创建协调器；timeout 为单个权限询问的等待时长（秒，默认 60）。
    public init(timeout: TimeInterval = 60) {
        self.timeout = timeout
    }

    // MARK: - PermissionPrompting

    /// 询问一次工具权限。
    ///
    /// - 命中会话规则（之前选过「本会话总是允许」同一工具）→ 立即返回
    ///   `.allowSession`，不发布、不排队；
    /// - 否则进入队列：空闲时立即成为活动请求并发布，忙时等前一个解决后按 FIFO 发布；
    /// - 返回决定与 resolve 时的选择一致（拒绝携带固定文案）。
    public func ask(_ request: PermissionRequest) async -> PermissionDecision {
        if let index = withdrawnBeforeAsk.firstIndex(of: request.id) {
            withdrawnBeforeAsk.remove(at: index)
            return PermissionDecision(choice: .deny, message: "权限请求已撤回")
        }
        if sessionAllowedTools.contains(request.toolName) {
            return PermissionDecision(choice: .allowSession)
        }
        return await withCheckedContinuation { continuation in
            // 该闭包在 actor 上下文中同步执行：注册与发布之间没有 await，
            // 因此不会出现「两个请求同时成为活动请求」的竞争。
            let entry = PendingEntry(request: request, continuation: continuation)
            if active == nil {
                active = entry
                publish()
                startTimeout(for: request.id)
            } else {
                queue.append(entry)
            }
        }
    }

    /// 撤回指定请求：恢复其 ask 为拒绝（「权限请求已撤回」），
    /// 若是活动请求则清空并发布下一个。尚未开始 ask 的先记下 id，
    /// 等询问到达时直接拒绝，避免已取消的请求仍弹出权限 sheet。
    public func cancel(_ requestID: String) async {
        if removeRequest(requestID: requestID, message: "权限请求已撤回") { return }
        guard !withdrawnBeforeAsk.contains(requestID) else { return }
        withdrawnBeforeAsk.append(requestID)
        if withdrawnBeforeAsk.count > maxWithdrawnBeforeAsk {
            withdrawnBeforeAsk.removeFirst()
        }
    }

    // MARK: - UI 交互

    /// 用用户的选择解决一个待确认请求（活动或排队中的都接受）。
    ///
    /// - 活动请求：记录会话规则（allowSession 时）、恢复对应 ask、然后发布下一个
    ///   排队请求；没有排队时发布 nil 清空 UI；
    /// - 排队请求：直接恢复其 ask，不影响当前活动请求；
    /// - 找不到匹配 id 时返回 false（可能已超时 / 已被撤回）。
    @discardableResult
    public func resolve(requestID: String, choice: PermissionPromptChoice) async -> Bool {
        if let entry = active, entry.request.id == requestID {
            active = nil
            finishTimeout(for: requestID)
            entry.continuation.resume(returning: decision(for: choice,
                                                          toolName: entry.request.toolName))
            promoteNext()
            return true
        }
        if let index = queue.firstIndex(where: { $0.request.id == requestID }) {
            let entry = queue.remove(at: index)
            entry.continuation.resume(returning: decision(for: choice,
                                                          toolName: entry.request.toolName))
            return true
        }
        return false
    }

    /// 当前活动（正在 UI 中展示）的请求；没有时返回 nil。
    public func pending() async -> PermissionRequest? {
        active?.request
    }

    /// UI 观察流：订阅立即收到当前活动请求（无则 nil），之后每次变化推送新值。
    ///
    /// - bufferingNewest(1)：UI 只关心最新状态，消费慢时丢弃旧值；
    /// - 支持多个订阅者（主窗口 / 菜单栏等），每个订阅者独立的缓冲；
    /// - 订阅随 AsyncStream 终止（调用方取消遍历）自动注销。
    public func updates() async -> AsyncStream<PermissionRequest?> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            subscribers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id) }
            }
            // 订阅即推送当前值：UI 据此重建 sheet 状态（例如窗口重建后）。
            continuation.yield(active?.request)
        }
    }

    /// 清空「本会话总是允许」规则；之后同工具重新需要用户确认。
    public func resetSessionRules() async {
        sessionAllowedTools.removeAll()
    }

    /// 清空所有未决请求（活动 + 排队），全部以「权限请求已撤回」拒绝。
    ///
    /// 会话结束 / 中断时调用：保证不会有 ask 永久挂起，也保证 UI 立即回到无请求状态。
    public func cancelAll() async {
        var entries: [PendingEntry] = []
        if let active {
            entries.append(active)
        }
        entries.append(contentsOf: queue)
        guard !entries.isEmpty else { return }
        active = nil
        queue.removeAll()
        for entry in entries {
            finishTimeout(for: entry.request.id)
            entry.continuation.resume(returning: PermissionDecision(choice: .deny,
                                                                    message: "权限请求已撤回"))
        }
        publish()
    }

    // MARK: - 私有实现

    /// 把用户选择转换为最终决定；allowSession 同时记入会话规则。
    private func decision(for choice: PermissionPromptChoice,
                          toolName: String) -> PermissionDecision {
        switch choice {
        case .allowOnce:
            return PermissionDecision(choice: .allowOnce)
        case .allowSession:
            sessionAllowedTools.insert(toolName)
            return PermissionDecision(choice: .allowSession)
        case .deny:
            return PermissionDecision(choice: .deny, message: "用户拒绝")
        }
    }

    /// 从活动 / 队列中移除请求并以指定拒绝消息恢复其 ask；返回是否命中。
    @discardableResult
    private func removeRequest(requestID: String, message: String) -> Bool {
        if let entry = active, entry.request.id == requestID {
            active = nil
            finishTimeout(for: requestID)
            entry.continuation.resume(returning: PermissionDecision(choice: .deny,
                                                                    message: message))
            promoteNext()
            return true
        }
        if let index = queue.firstIndex(where: { $0.request.id == requestID }) {
            let entry = queue.remove(at: index)
            entry.continuation.resume(returning: PermissionDecision(choice: .deny,
                                                                    message: message))
            return true
        }
        return false
    }

    /// 当前请求解决后：发布下一个排队请求；队列为空时发布 nil 清空 UI。
    /// 直接 A → B 过渡（不插入中间 nil），避免 sheet 闪断。
    private func promoteNext() {
        if queue.isEmpty {
            active = nil
        } else {
            let next = queue.removeFirst()
            active = next
            startTimeout(for: next.request.id)
        }
        publish()
    }

    /// 把当前活动请求（或 nil）推送给所有订阅者。
    private func publish() {
        let value = active?.request
        for continuation in subscribers.values {
            continuation.yield(value)
        }
    }

    /// 注销一个订阅者（AsyncStream 终止时回调）。
    private func removeSubscriber(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    /// 为活动请求启动超时计时：timeout 秒后仍未被解决则 fail closed。
    private func startTimeout(for requestID: String) {
        let timeout = self.timeout
        // 弱引用 self：协调器释放后任务自然结束，不让计时器延长其生命周期。
        timeoutTasks[requestID] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            await self?.expire(requestID: requestID)
        }
    }

    /// 取消并移除指定请求的超时任务（请求已被解决 / 撤回）。
    private func finishTimeout(for requestID: String) {
        timeoutTasks.removeValue(forKey: requestID)?.cancel()
    }

    /// 超时到期：若该请求仍是活动请求，以「权限确认超时」拒绝并发布下一个。
    private func expire(requestID: String) {
        timeoutTasks.removeValue(forKey: requestID)
        guard let entry = active, entry.request.id == requestID else { return }
        active = nil
        entry.continuation.resume(returning: PermissionDecision(choice: .deny,
                                                                message: "权限确认超时"))
        promoteNext()
    }
}
