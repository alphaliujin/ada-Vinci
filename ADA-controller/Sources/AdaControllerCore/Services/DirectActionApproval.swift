// DirectActionApproval.swift
// 直连操作的审批门闩：helper 只能“申请”，不能替用户批准。
//
// 安全性质：
// - submit 挂起直到用户显式批准/拒绝/超时；
// - 唯一例外是 readOnlyTools 中的只读工具：authorizeReadOnly 直接授权、
//   不生成待审批请求；exec 与写入/编辑/删除/结束进程仍只能走 submit；
// - approveOnce 一次性：请求从待办移除后才构造 ApprovedDirectAction；
// - ApprovedDirectAction 的构造器 fileprivate，只能由本文件产生；
// - 参数在申请时以 Data 冻结，UI 只能回传请求 ID，无法替换参数；
// - 会话切换/结束会拒绝全部未决请求；默认 60 秒超时，超时零执行。

import Foundation

/// 一条待审批的直连操作（展示给用户）。
public struct DirectActionRequest: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let sessionID: UUID
    public let machineID: UUID
    public let machineName: String
    public let tool: String
    /// 申请时冻结的完整参数（JSON）。
    public let argumentsData: Data
    /// true 表示中继远程工具的逐次确认（由 helper 执行，App 只批准/拒绝）。
    public let isRelay: Bool

    public init(id: UUID, sessionID: UUID, machineID: UUID, machineName: String,
                tool: String, argumentsData: Data, isRelay: Bool = false) {
        self.id = id
        self.sessionID = sessionID
        self.machineID = machineID
        self.machineName = machineName
        self.tool = tool
        self.argumentsData = argumentsData
        self.isRelay = isRelay
    }

    /// 参数的可读文本（可能包含待写入内容，仅供审批界面展示）。
    public var argumentsText: String {
        String(decoding: argumentsData, as: UTF8.self)
    }
}

/// 用户批准后的不可变操作；只能由 DirectActionApproval 构造。
public struct ApprovedDirectAction: Equatable, Sendable {
    public let requestID: UUID
    public let sessionID: UUID
    public let machineID: UUID
    public let machineName: String
    public let tool: String
    public let argumentsData: Data
    /// 是否为中继远程工具（App 不执行，仅表示已批准）。
    public let isRelay: Bool

    fileprivate init(_ request: DirectActionRequest) {
        self.requestID = request.id
        self.sessionID = request.sessionID
        self.machineID = request.machineID
        self.machineName = request.machineName
        self.tool = request.tool
        self.argumentsData = request.argumentsData
        self.isRelay = request.isRelay
    }
}

/// 串行审批门闩（actor）：同一时刻向 UI 发布一个待确认请求。
public actor DirectActionApproval {
    public enum Outcome: Equatable, Sendable {
        case allowed(ApprovedDirectAction)
        case denied(String)
    }

    /// 只读工具名单：读取类操作由 App 直接放行，不弹审批。
    /// exec 与所有写入/编辑/删除/结束进程仍必须逐次确认。
    public static let readOnlyTools: Set<String> = [
        "file_read", "file_list", "file_stat", "process_list", "system_info",
    ]

    private let timeout: Duration
    private var activeSessionID: UUID?
    private var pending: [UUID: DirectActionRequest] = [:]
    private var continuations: [UUID: CheckedContinuation<Outcome, Never>] = [:]
    private var order: [UUID] = []
    private var timeoutTasks: [UUID: Task<Void, Never>] = [:]
    /// 已撤回但尚未 submit 的请求 id（cancel 先于申请到达）。
    /// 有界 FIFO：id 由 helper 每次新生成，丢失最旧记录只会让迟到申请重新
    /// 弹审批，不会误放行；不记录则会在用户取消后仍弹出审批并执行。
    private var withdrawn: [UUID] = []
    private let maxWithdrawn = 256
    private var updatesContinuation: AsyncStream<DirectActionRequest?>.Continuation?

    public init(timeout: Duration = .seconds(60)) {
        self.timeout = timeout
    }

    // MARK: - 会话生命周期

    /// 开始一个会话；切换到不同会话时拒绝旧会话的全部未决请求。
    public func beginSession(_ id: UUID) {
        if let active = activeSessionID, active != id {
            cancelAll(reason: "会话已切换")
        }
        activeSessionID = id
    }

    /// 结束会话：拒绝其全部未决请求。
    public func endSession(_ id: UUID) {
        guard activeSessionID == id else { return }
        cancelAll(reason: "会话已结束")
        activeSessionID = nil
    }

    // MARK: - helper 侧（只能申请）

    /// 提交一次直连操作申请；挂起直到批准/拒绝/超时。
    public func submit(sessionID: UUID,
                       machineID: UUID,
                       machineName: String,
                       tool: String,
                       arguments: Data,
                       requestID: UUID = UUID()) async -> Outcome {
        guard activeSessionID == sessionID else {
            return .denied("会话已切换或结束，拒绝执行")
        }
        // cancel 可能先于本申请到达（helper 走独立连接）；已撤回的申请不得
        // 再创建审批，否则用户取消后仍会弹窗并在批准后执行。
        if let index = withdrawn.firstIndex(of: requestID) {
            withdrawn.remove(at: index)
            return .denied("调用已取消")
        }
        // 重复 ID 不得替换已展示的待审批请求（否则可用同一 ID 偷换参数）。
        guard pending[requestID] == nil else {
            return .denied("重复的请求 ID，拒绝执行")
        }
        let request = DirectActionRequest(id: requestID, sessionID: sessionID,
                                          machineID: machineID, machineName: machineName,
                                          tool: tool, argumentsData: arguments)
        return await withCheckedContinuation { continuation in
            pending[request.id] = request
            continuations[request.id] = continuation
            order.append(request.id)
            publish()
            let timeout = self.timeout
            timeoutTasks[request.id] = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                await self?.finish(request.id, outcome: .denied("审批超时，已拒绝执行"))
            }
        }
    }

    // MARK: - App 侧（只回传请求 ID）

    /// 提交一次中继远程工具审批申请（不区分只读，调用方保证逐次提交）。
    public func submitRelay(sessionID: UUID,
                            machineName: String,
                            tool: String,
                            arguments: Data,
                            requestID: UUID = UUID()) async -> Outcome {
        let name = machineName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            return .denied("机器名称为空，拒绝执行")
        }
        guard activeSessionID == sessionID else {
            return .denied("会话已切换或结束，拒绝执行")
        }
        if let index = withdrawn.firstIndex(of: requestID) {
            withdrawn.remove(at: index)
            return .denied("调用已取消")
        }
        guard pending[requestID] == nil else {
            return .denied("重复的请求 ID，拒绝执行")
        }
        let request = DirectActionRequest(id: requestID, sessionID: sessionID,
                                          machineID: UUID(), machineName: name,
                                          tool: tool, argumentsData: arguments,
                                          isRelay: true)
        return await withCheckedContinuation { continuation in
            pending[request.id] = request
            continuations[request.id] = continuation
            order.append(request.id)
            publish()
            let timeout = self.timeout
            timeoutTasks[request.id] = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                await self?.finish(request.id, outcome: .denied("审批超时，已拒绝执行"))
            }
        }
    }

    /// 只读工具的直接授权：不创建待审批请求，也不发布到 UI。
    /// 非只读工具、会话不匹配或该请求已被撤回时返回 nil，调用方应回退到
    /// submit 审批（submit 会消费撤回记录并拒绝）。
    public func authorizeReadOnly(sessionID: UUID,
                                  machineID: UUID,
                                  machineName: String,
                                  tool: String,
                                  arguments: Data,
                                  requestID: UUID = UUID()) -> ApprovedDirectAction? {
        guard activeSessionID == sessionID,
              Self.readOnlyTools.contains(tool),
              !withdrawn.contains(requestID) else {
            return nil
        }
        let request = DirectActionRequest(id: requestID, sessionID: sessionID,
                                          machineID: machineID, machineName: machineName,
                                          tool: tool, argumentsData: arguments)
        return ApprovedDirectAction(request)
    }

    /// 当前待审批请求（UI 展示用）。
    public func currentRequest() -> DirectActionRequest? {
        order.first.flatMap { pending[$0] }
    }

    /// 观察待审批请求变化（单消费者）。
    public func updates() -> AsyncStream<DirectActionRequest?> {
        let (stream, continuation) = AsyncStream<DirectActionRequest?>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        updatesContinuation = continuation
        continuation.yield(currentRequest())
        return stream
    }

    /// 允许这一次并返回不可变操作；请求不存在/已处理/会话已切换时返回 nil。
    public func approveOnce(requestID: UUID) -> ApprovedDirectAction? {
        guard let request = pending[requestID] else { return nil }
        let action = ApprovedDirectAction(request)
        finish(requestID, outcome: .allowed(action))
        return action
    }

    /// 拒绝一次请求。
    @discardableResult
    public func deny(requestID: UUID, reason: String) -> Bool {
        guard pending[requestID] != nil else { return false }
        finish(requestID, outcome: .denied(reason))
        return true
    }

    /// 撤回一次申请：未决请求立即以拒绝收尾；尚未 submit 的先记下 id，
    /// 等申请到达时直接拒绝（helper 的 cancel 走独立连接，可能先于申请）。
    public func withdraw(requestID: UUID) {
        if pending[requestID] != nil {
            finish(requestID, outcome: .denied("调用已取消"))
            return
        }
        guard !withdrawn.contains(requestID) else { return }
        withdrawn.append(requestID)
        if withdrawn.count > maxWithdrawn {
            withdrawn.removeFirst()
        }
    }

    /// 拒绝全部未决请求（会话切换/结束/删除机器）。
    public func cancelAll(reason: String) {
        for id in order { finish(id, outcome: .denied(reason)) }
    }

    /// 只拒绝指定机器的未决请求（删除该直连机器时使用）。
    public func cancelAll(machineID: UUID, reason: String) {
        for id in order where pending[id]?.machineID == machineID {
            finish(id, outcome: .denied(reason))
        }
    }

    // MARK: - 内部

    private func finish(_ id: UUID, outcome: Outcome) {
        guard let continuation = continuations.removeValue(forKey: id) else { return }
        pending.removeValue(forKey: id)
        order.removeAll { $0 == id }
        timeoutTasks.removeValue(forKey: id)?.cancel()
        continuation.resume(returning: outcome)
        publish()
    }

    private func publish() {
        updatesContinuation?.yield(currentRequest())
    }
}
