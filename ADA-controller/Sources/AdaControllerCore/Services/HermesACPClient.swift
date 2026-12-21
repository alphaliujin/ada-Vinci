// HermesACPClient.swift
// Hermes ACP 的 JSON-RPC 2.0 NDJSON 客户端：请求/响应关联、通知分发、agent 请求应答。
//
// 约定：
// - 每行一个 JSON 对象；客户端请求 id 从 1 递增；
// - 响应（有 id 无 method）按 id 恢复等待中的请求；错误对象转为 .rpc；
// - 通知（无 id 有 method）await 处理器，保证事件顺序与到达顺序一致；
// - agent→client 请求（有 id 有 method）由处理器返回 Reply；nil 时回
//   JSON-RPC -32601 Method not found（fail closed）；
// - 非法行忽略，不抛错、不崩溃；
// - 每个请求有超时（默认 defaultTimeout）；超时后移除挂起项，迟到响应忽略。

import Foundation

/// Hermes ACP 客户端错误。
public enum HermesACPError: Error, Equatable, Sendable {
    case processExited
    case timeout
    case rpc(code: Int, message: String)
    case invalidResponse(String)
}

extension HermesACPError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .processExited: return "Hermes 进程已退出"
        case .timeout: return "Hermes 请求超时"
        case .rpc(let code, let message): return "Hermes 错误（\(code)）：\(message)"
        case .invalidResponse(let detail): return "Hermes 响应无效：\(detail)"
        }
    }
}

/// ACP JSON-RPC 客户端（actor）。
public actor HermesACPClient {

    /// agent→client 请求的应答。
    /// result 只承载 JSON 兼容值（String/Number/Bool/Array/Dictionary/null），
    /// 构造后不再修改；据此声明 @unchecked Sendable 以跨 actor 传递。
    public enum Reply: @unchecked Sendable {
        case result([String: Any])
        case error(code: Int, message: String)
    }

    public typealias NotificationHandler = @Sendable (String, [String: Any]) async -> Void
    public typealias RequestHandler = @Sendable (Int, String, [String: Any]) async -> Reply?

    private let write: @Sendable (Data) async -> Void
    private let defaultTimeout: TimeInterval
    private var nextID = 0
    private var pending: [Int: CheckedContinuation<Result<[String: Any], HermesACPError>, Never>] = [:]
    private var timeoutTasks: [Int: Task<Void, Never>] = [:]
    /// 响应先于挂起注册到达时的暂存（同一 actor 内可重入写导致）。
    /// 仅用于覆盖极短的注册竞态窗口，设上限防止恶意/失控进程用未知 id 撑爆内存。
    private var earlyResponses: [Int: Result<[String: Any], HermesACPError>] = [:]
    private let maxEarlyResponses = 256
    private var notificationHandler: NotificationHandler?
    private var requestHandler: RequestHandler?

    public init(write: @escaping @Sendable (Data) async -> Void,
                defaultTimeout: TimeInterval = 5) {
        self.write = write
        self.defaultTimeout = defaultTimeout
    }

    public func setHandlers(notification: @escaping NotificationHandler,
                            request: @escaping RequestHandler) {
        notificationHandler = notification
        requestHandler = request
    }

    /// 发送请求并等待匹配 id 的响应；超时返回 .timeout。
    public func request(_ method: String,
                        params: [String: Any],
                        timeout: TimeInterval? = nil) async -> Result<[String: Any], HermesACPError> {
        await performRequest(method, params: params,
                             timeout: timeout ?? defaultTimeout, hasTimeout: true)
    }

    /// 发送不设超时的请求（例如等待整轮完成的 session/prompt）。
    public func requestWithoutTimeout(_ method: String,
                                      params: [String: Any]) async -> Result<[String: Any], HermesACPError> {
        await performRequest(method, params: params, timeout: 0, hasTimeout: false)
    }

    private func performRequest(_ method: String,
                                params: [String: Any],
                                timeout: TimeInterval,
                                hasTimeout: Bool) async -> Result<[String: Any], HermesACPError> {
        nextID += 1
        let id = nextID
        let message: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params,
        ]
        guard let line = try? JSONLineCodec.line(message) else {
            return .failure(.invalidResponse("请求无法序列化"))
        }
        await write(line)
        return await withCheckedContinuation { continuation in
            if let early = earlyResponses.removeValue(forKey: id) {
                continuation.resume(returning: early)
                return
            }
            pending[id] = continuation
            guard hasTimeout else { return }
            timeoutTasks[id] = Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(0, timeout)))
                guard !Task.isCancelled else { return }
                await self?.timeout(id)
            }
        }
    }

    /// 发送通知（无 id，不等待响应）。
    public func notify(_ method: String, params: [String: Any]) async {
        let message: [String: Any] = [
            "jsonrpc": "2.0",
            "method": method,
            "params": params,
        ]
        if let line = try? JSONLineCodec.line(message) {
            await write(line)
        }
    }

    /// 处理一行来自 stdout 的 JSON-RPC 消息。
    public func handleLine(_ line: Data) async {
        guard let object = JSONLineCodec.object(from: line) else { return }
        if let method = object["method"] as? String {
            let params = object["params"] as? [String: Any] ?? [:]
            if let id = integerID(object["id"]) {
                let handler = requestHandler
                // agent 请求独立任务处理：权限询问可能等待用户很久，不能阻塞
                // stdout 读循环（否则通知、取消与后续请求都会卡住）。
                Task { [weak self] in
                    let reply: Reply? = if let handler {
                        await handler(id, method, params)
                    } else {
                        nil
                    }
                    await self?.writeReply(reply, id: id)
                }
            } else if let handler = notificationHandler {
                await handler(method, params)
            }
            return
        }
        guard let id = integerID(object["id"]) else { return }
        let result: Result<[String: Any], HermesACPError>
        if let error = object["error"] as? [String: Any] {
            let code = integerID(error["code"]) ?? -32603
            let message = error["message"] as? String ?? "未知错误"
            result = .failure(.rpc(code: code, message: message))
        } else if let payload = object["result"] as? [String: Any] {
            result = .success(payload)
        } else if object.keys.contains("result") {
            result = .success([:])
        } else {
            result = .failure(.invalidResponse("缺少 result/error"))
        }
        if let continuation = pending.removeValue(forKey: id) {
            timeoutTasks.removeValue(forKey: id)?.cancel()
            continuation.resume(returning: result)
        } else if earlyResponses.count < maxEarlyResponses {
            earlyResponses[id] = result
        }
    }

    /// 进程退出/停止时把所有挂起请求以给定错误收尾。
    public func failAllPending(_ error: HermesACPError) {
        for task in timeoutTasks.values { task.cancel() }
        timeoutTasks.removeAll()
        let continuations = pending.values
        pending.removeAll()
        earlyResponses.removeAll()
        for continuation in continuations {
            continuation.resume(returning: .failure(error))
        }
    }

    // MARK: - 私有实现

    private func timeout(_ id: Int) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        timeoutTasks.removeValue(forKey: id)
        continuation.resume(returning: .failure(.timeout))
    }

    private func writeReply(_ reply: Reply?, id: Int) async {
        let object: [String: Any]
        switch reply {
        case .result(let result)?:
            object = ["jsonrpc": "2.0", "id": id, "result": result]
        case .error(let code, let message)?:
            object = ["jsonrpc": "2.0", "id": id,
                      "error": ["code": code, "message": message]]
        case nil:
            object = ["jsonrpc": "2.0", "id": id,
                      "error": ["code": -32601, "message": "Method not found"]]
        }
        if let line = try? JSONLineCodec.line(object) {
            await write(line)
        }
    }

    private func integerID(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }
}
