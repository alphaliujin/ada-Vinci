import Foundation
import Network
import AdaProtocol

/// 把协议通道桥接到 `dialAddr` 的 TCP 连接（语义对齐 Go `internal/agent/forward.go`）。
///
/// 收尾顺序（protocol.md §3.5）：
/// - 通道 → TCP：读到 EOF 后向 TCP 发送 FIN（半关闭，仍可接收）；读到
///   `CloseError` 时记为对端关闭并取消连接。
/// - TCP → 通道：读到 EOF 后以 NORMAL 关闭通道；上游读错误若由对端 CLOSE
///   触发（`peerClosed`）按 NORMAL 收尾，否则以 PROTOCOL_VIOLATION 关闭、
///   取消连接并排空通道读侧。
/// - 拨号失败（含 10s 超时）：以 REJECTED 关闭通道并排空读侧，归还流控信用，
///   避免 relay 桥接泵永久阻塞。
/// - 两个方向都结束后才返回；返回时 TCP 连接已关闭。
public enum Forward {
    private static let dialTimeout: Duration = .seconds(10)

    public static func run(channel: Channel, dialAddr: String) async -> Error? {
        guard let (host, port) = parse(dialAddr),
              let nwPort = NWEndpoint.Port(rawValue: port) else {
            await reject(channel)
            return ProtocolError.violation("非法拨号地址: \(dialAddr)")
        }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        do {
            try await start(conn, queue: DispatchQueue(label: "ada.forward"))
        } catch {
            conn.cancel()
            await reject(channel)
            return error
        }
        defer { conn.cancel() }

        // peerClosed 标记 conn 是被对端 CLOSE 间接关闭的：此时 TCP→通道方向
        // 读到的 NWError 属正常收尾，不能误报 PROTOCOL_VIOLATION。
        let peerClosed = AtomicFlag()
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                // 通道 → TCP
                while true {
                    do {
                        guard let chunk = try await channel.read() else { break }
                        try await send(conn, chunk)
                    } catch {
                        // 读端错误（含 CloseError）：连接已不可用，必须真关，
                        // 否则 TCP→通道方向的 receive 可能永久阻塞。
                        if error is CloseError { peerClosed.set() }
                        conn.cancel()
                        return
                    }
                }
                // 通道干净 EOF：向 TCP 发 FIN，半关闭写方向（仍可接收回声）。
                try? await sendFinal(conn)
            }
            group.addTask {
                // TCP → 通道
                do {
                    while let chunk = try await receive(conn) {
                        if chunk.isEmpty { continue }
                        try await channel.write(chunk)
                    }
                    await channel.close()
                } catch {
                    // 排空通道读侧：半关闭纪律允许对端在本端 CLOSE 后继续发完
                    // 在途数据；无人读则其流控 Write 永久挂起。
                    if peerClosed.get {
                        // conn 因对端 CLOSE 被同侧关闭：正常收尾，回送 NORMAL，
                        // 不能把客户端的正常半关闭渲染成协议错误。
                        await channel.close()
                    } else {
                        // 上游 TCP 读错误（对端 reset 等）：协议 v1 无专用错误码，
                        // 以 PROTOCOL_VIOLATION 作通用异常关闭。
                        await channel.close(reason: .protocolViolation)
                        conn.cancel() // 唤醒通道→TCP 方向，否则其读取可能永久阻塞
                    }
                    drain(channel)
                }
            }
            await group.waitForAll()
        }
        return nil
    }

    // MARK: - 拨号

    private static func parse(_ addr: String) -> (String, UInt16)? {
        let parts = addr.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let port = UInt16(parts[1]), !parts[0].isEmpty else { return nil }
        return (String(parts[0]), port)
    }

    /// 等待连接就绪；`ResumeOnce` 保证 continuation 只恢复一次
    /// （状态回调线程与超时任务可能竞争）。
    private static func start(_ conn: NWConnection, queue: DispatchQueue) async throws {
        let once = ResumeOnce()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.claim() { cont.resume() }
                case .failed(let error), .waiting(let error):
                    // .waiting 常见于 ECONNREFUSED 等拨号失败：Network.framework
                    // 会保持重试，而 Go Dialer 语义是立即失败，故按拨号失败处理。
                    if once.claim() { cont.resume(throwing: error) }
                case .cancelled:
                    if once.claim() { cont.resume(throwing: TransportError.closed) }
                default:
                    break
                }
            }
            conn.start(queue: queue)
            Task {
                try? await Task.sleep(for: dialTimeout)
                guard once.claim() else { return }
                conn.cancel()
                cont.resume(throwing: NWError.posix(.ETIMEDOUT))
            }
        }
    }

    /// 拨号前的业务拒绝：关闭通道并排空读侧（返回流控信用）。
    private static func reject(_ channel: Channel) async {
        await channel.close(reason: .rejected)
        drain(channel)
    }

    private static func drain(_ channel: Channel) {
        Task {
            while let _ = try? await channel.read() {}
        }
    }

    // MARK: - NWConnection 桥接原语

    private static func send(_ conn: NWConnection, _ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    private static func sendFinal(_ conn: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: nil, contentContext: .finalMessage, isComplete: true,
                      completion: .contentProcessed { error in
                          if let error { cont.resume(throwing: error) } else { cont.resume() }
                      })
        }
    }

    /// 返回 nil 表示对端已发完并关闭写方向（EOF）；空 Data 表示未完成、继续读。
    private static func receive(_ conn: NWConnection) async throws -> Data? {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, Error>) in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                if let error { cont.resume(throwing: error); return }
                if let data, !data.isEmpty { cont.resume(returning: data); return }
                if isComplete { cont.resume(returning: nil); return }
                cont.resume(returning: Data())
            }
        }
    }
}

/// 仅允许一次成功的 claim：用于状态回调与超时任务之间的恢复仲裁。
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }
}
