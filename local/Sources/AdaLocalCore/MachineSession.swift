import Foundation
import AdaProtocol

public enum MachineSessionError: Error, Equatable, Sendable {
    case unknownMachine
    case closed
    case protocolError(String)
    case toolError(code: Int, message: String)
}

struct UnsentCallCancellation: Error {}

/// 一次性结果盒：读者与计时器竞速，只有第一个 resolve 生效，其余被忽略。
private final class OneShotBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Result<T, Error>?
    private var continuation: CheckedContinuation<Result<T, Error>, Never>?

    func install(_ continuation: CheckedContinuation<Result<T, Error>, Never>) {
        lock.lock()
        if let stored {
            lock.unlock()
            continuation.resume(returning: stored)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func resolve(_ result: Result<T, Error>) {
        lock.lock()
        guard stored == nil else {
            lock.unlock()
            return
        }
        stored = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: result)
    }
}

/// 一台机器上的 MCP 会话：一条 exec 通道上的 JSON-RPC 客户端。
/// initialize 带有界竞速（超时即失败，不依赖对端回关）；tools/call 串行执行；
/// 期间收到的 `ada/stdout`/`ada/stderr` 通知解码后转发给调用方。
public actor MachineSession {
    private let channel: Channel
    private var buffer = Data()
    /// 长行分块到达时的未扫描起点；消费一行后重置为 buffer.startIndex。
    private var unscannedStart: Data.Index = Data().startIndex
    private let maxLineBytes = 64 << 20
    private var nextID: Int = 1
    private var initialized = false
    private var currentRequestID: Int?
    private var currentToken: UUID?
    /// 已取消但尚未成为当前调用的 token：acquire 后据此直接放弃执行。
    private var cancelledTokens: Set<UUID> = []
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(channel: Channel) { self.channel = channel }

    public func initialize(timeout: Duration = .seconds(10)) async throws {
        if initialized { return }
        let id = allocateID()
        try await send(["jsonrpc": "2.0", "id": id, "method": "initialize",
                        "params": ["protocolVersion": "2025-06-18"]])

        // 读者与计时器竞速，不能只靠关闭通道：Channel.close 是发送半关闭，
        // 不会唤醒本地 readWaiters；对端若卡死永不回关，等待会无限挂起。
        // 超时后不等待读者的 loser 任务（withThrowingTaskGroup 作用域退出会等它）。
        let box = OneShotBox<[String: Any]>()
        let reader = Task { [weak self] in
            guard let self else {
                box.resolve(.failure(MachineSessionError.closed))
                return
            }
            do {
                box.resolve(.success(try await self.readResponse(id: id)))
            } catch {
                box.resolve(.failure(error))
            }
        }
        let channel = self.channel
        let timer = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            box.resolve(.failure(MachineSessionError.protocolError("initialize 超时")))
            // 尽力告知对端；读者是否被唤醒不影响本端超时返回。
            await channel.close()
        }
        let outcome = await withCheckedContinuation { box.install($0) }
        reader.cancel()
        timer.cancel()

        let response = try outcome.get()
        if response["error"] != nil {
            throw MachineSessionError.protocolError("initialize 失败")
        }
        initialized = true
    }

    public func call(token: UUID, tool: String, arguments: Data,
                     onOutput: (@Sendable (String, Data) -> Void)?) async throws -> Data {
        await acquire()
        defer { release() }
        if cancelledTokens.remove(token) != nil || Task.isCancelled { throw UnsentCallCancellation() }
        try await initialize()
        if cancelledTokens.remove(token) != nil || Task.isCancelled { throw UnsentCallCancellation() }
        let id = allocateID()
        currentRequestID = id
        currentToken = token
        defer {
            currentRequestID = nil
            currentToken = nil
            cancelledTokens.remove(token)
        }
        let args = (try? JSONSerialization.jsonObject(with: arguments)) as? [String: Any] ?? [:]
        try await send(["jsonrpc": "2.0", "id": id, "method": "tools/call",
                        "params": ["name": tool, "arguments": args]])
        let response = try await readResponse(id: id, onOutput: onOutput)
        if let error = response["error"] as? [String: Any] {
            let code = (error["code"] as? NSNumber)?.intValue ?? -32603
            let message = error["message"] as? String ?? "工具调用失败"
            throw MachineSessionError.toolError(code: code, message: message)
        }
        let result = response["result"] ?? [:]
        return try JSONSerialization.data(withJSONObject: result)
    }

    /// 轻量活性检查：空闲会话上发 MCP ping。正在执行调用时直接视为存活
    /// （调用本身就在证明会话可用），避免刷新被长命令阻塞。
    public func ping(timeout: Duration = .seconds(5)) async throws {
        if busy { return }
        busy = true
        defer { release() }
        try await initialize()
        let id = allocateID()
        try await send(["jsonrpc": "2.0", "id": id, "method": "ping"])

        // 与 initialize 相同的读者/计时器竞速：对端不回 ping 时必须有界返回，
        // 并关闭通道让会话失效。
        let box = OneShotBox<[String: Any]>()
        let reader = Task { [weak self] in
            guard let self else {
                box.resolve(.failure(MachineSessionError.closed))
                return
            }
            do {
                box.resolve(.success(try await self.readResponse(id: id)))
            } catch {
                box.resolve(.failure(error))
            }
        }
        let channel = self.channel
        let timer = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            box.resolve(.failure(MachineSessionError.protocolError("ping 超时")))
            await channel.close()
        }
        let outcome = await withCheckedContinuation { box.install($0) }
        reader.cancel()
        timer.cancel()

        let response = try outcome.get()
        if response["error"] != nil {
            throw MachineSessionError.protocolError("ping 失败")
        }
    }

    /// 只取消 token 对应的那次调用。排队中的调用记录后由 call 自行放弃；
    /// 只有它恰好是当前在途调用时才向远端发送 cancelled，避免误杀其他
    /// 客户端（其他 MCP 连接）正在执行的请求。
    public func cancel(token: UUID) async {
        cancelledTokens.insert(token)
        guard currentToken == token, let id = currentRequestID else { return }
        try? await send(["jsonrpc": "2.0", "method": "notifications/cancelled",
                         "params": ["requestId": id]])
    }

    public func close() async { await channel.close() }

    private func allocateID() -> Int {
        defer { nextID += 1 }
        return nextID
    }

    // MARK: - 串行闸门

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            // 所有权直接转交给下一个等待者，busy 保持 true。
            waiters.removeFirst().resume()
        }
    }

    // MARK: - 读写

    private func send(_ object: [String: Any]) async throws {
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0a)
        try await channel.write(data)
    }

    private func readResponse(id: Int,
                              onOutput: (@Sendable (String, Data) -> Void)? = nil) async throws -> [String: Any] {
        while true {
            let line = try await readLine()
            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
                throw MachineSessionError.protocolError("非法 JSON 行")
            }
            if let method = object["method"] as? String,
               method == "ada/stdout" || method == "ada/stderr" {
                if let params = object["params"] as? [String: Any],
                   let b64 = params["data"] as? String,
                   let data = Data(base64Encoded: b64) {
                    onOutput?(method, data)
                }
                continue
            }
            if let got = (object["id"] as? NSNumber)?.intValue, got == id {
                return object
            }
        }
    }

    private func readLine() async throws -> Data {
        while true {
            // 从上次扫描位置继续找换行：长行分块到达时避免每次从头重扫（O(n²)）。
            if let index = buffer[unscannedStart..<buffer.endIndex].firstIndex(of: 0x0a) {
                let line = Data(buffer[..<index])
                buffer.removeSubrange(...index)
                unscannedStart = buffer.startIndex
                if line.isEmpty { continue }
                guard line.count <= maxLineBytes else {
                    throw MachineSessionError.protocolError("响应行超过 64 MiB 上限")
                }
                return line
            }
            guard buffer.count <= maxLineBytes else {
                unscannedStart = buffer.startIndex
                throw MachineSessionError.protocolError("响应行超过 64 MiB 上限")
            }
            do {
                guard let chunk = try await channel.read() else { throw MachineSessionError.closed }
                buffer.append(chunk)
            } catch let close as CloseError {
                if close.reason == .unknownMachine { throw MachineSessionError.unknownMachine }
                throw MachineSessionError.closed
            } catch is ChannelError {
                throw MachineSessionError.closed
            }
        }
    }
}
