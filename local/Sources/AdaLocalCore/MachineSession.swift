import Foundation
import AdaProtocol

public enum MachineSessionError: Error, Equatable, Sendable {
    case unknownMachine
    case closed
    case protocolError(String)
    case toolError(code: Int, message: String)
}

/// 一台机器上的 MCP 会话：一条 exec 通道上的 JSON-RPC 客户端。
/// initialize 带超时看门狗（超时关闭通道）；tools/call 串行执行；
/// 期间收到的 `ada/stdout`/`ada/stderr` 通知解码后转发给调用方。
public actor MachineSession {
    private let channel: Channel
    private var buffer = Data()
    private var nextID: Int = 1
    private var initialized = false
    private var currentRequestID: Int?
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(channel: Channel) { self.channel = channel }

    public func initialize(timeout: Duration = .seconds(10)) async throws {
        if initialized { return }
        let id = allocateID()
        try await send(["jsonrpc": "2.0", "id": id, "method": "initialize",
                        "params": ["protocolVersion": "2025-06-18"]])
        // 超时看门狗：关闭通道，对端（AdaAgent 在 serve 返回后会关闭通道）
        // 回关后本地阻塞中的 read 立即失败，保证 initialize 不会永久挂起。
        let watchdog = Task { [channel] in
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled { await channel.close() }
        }
        defer { watchdog.cancel() }
        let response = try await readResponse(id: id)
        if response["error"] != nil {
            throw MachineSessionError.protocolError("initialize 失败")
        }
        initialized = true
    }

    public func call(tool: String, arguments: Data,
                     onOutput: (@Sendable (String, Data) -> Void)?) async throws -> Data {
        await acquire()
        defer { release() }
        try await initialize()
        let id = allocateID()
        currentRequestID = id
        defer { currentRequestID = nil }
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

    public func cancelCurrent() async {
        guard let id = currentRequestID else { return }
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
            if let index = buffer.firstIndex(of: 0x0a) {
                let line = Data(buffer[..<index])
                buffer.removeSubrange(...index)
                if line.isEmpty { continue }
                return line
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
