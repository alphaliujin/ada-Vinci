import Foundation
import Network
import AdaProtocol

/// 一条本地转发的运行时状态。
public struct ForwardStatus: Sendable, Equatable {
    public var listenPort: UInt16
    public var machine: String
    public var dialAddr: String
    public var activeConnections: Int

    public init(listenPort: UInt16, machine: String, dialAddr: String, activeConnections: Int) {
        self.listenPort = listenPort
        self.machine = machine
        self.dialAddr = dialAddr
        self.activeConnections = activeConnections
    }
}

public enum ForwardManagerError: Error, Equatable {
    case portInUse(UInt16)
    case invalidConfiguration
}

/// 本地端口转发管理接口（由 daemon/CLI 驱动）。
public protocol ForwardManaging: Sendable {
    func start(_ configs: [ForwardConfig]) async throws
    func add(_ config: ForwardConfig) async throws
    func remove(port: UInt16) async
    func list() async -> [ForwardStatus]
    func stop() async
}

/// 监听 127.0.0.1 并把每个 TCP 连接桥接到 relay 的 tcp-forward 通道。
///
/// 安全约束：监听端点固定为回环地址，绝不绑定通配/外部接口。
public actor ForwardManager: ForwardManaging {
    private let opener: RelayOpening

    private final class Entry: @unchecked Sendable {
        let config: ForwardConfig
        let listener: NWListener
        /// 按条目身份计数：旧 listener 迟到的 accept 只增减它自己的计数，
        /// 不会污染同端口上 remove 后重新 add 出来的新条目。
        let active = ActiveCounter()
        init(config: ForwardConfig, listener: NWListener) {
            self.config = config
            self.listener = listener
        }
    }

    /// 活动连接计数（仅在 actor 内读写，加锁使 @unchecked Sendable 成立）。
    private final class ActiveCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func increment() { lock.lock(); value += 1; lock.unlock() }
        func decrement() { lock.lock(); value -= 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    private var entries: [UInt16: Entry] = [:]

    public init(opener: RelayOpening) { self.opener = opener }

    public func start(_ configs: [ForwardConfig]) async throws {
        for config in configs { try await add(config) }
    }

    public func add(_ config: ForwardConfig) async throws {
        guard config.listenPort > 0, entries[config.listenPort] == nil else {
            throw ForwardManagerError.portInUse(config.listenPort)
        }
        // requiredLocalEndpoint 同时指定端口与地址：只绑回环。
        let params = NWParameters.tcp
        guard let port = NWEndpoint.Port(rawValue: config.listenPort) else {
            throw ForwardManagerError.invalidConfiguration
        }
        params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host("127.0.0.1"), port: port)
        let listener: NWListener
        do { listener = try NWListener(using: params) }
        catch { throw ForwardManagerError.portInUse(config.listenPort) }

        let entry = Entry(config: config, listener: listener)
        entries[config.listenPort] = entry
        // 弱持有条目：条目被 remove 后自然释放，旧 listener 不会因闭包而泄漏；
        // 此时迟到的连接直接取消（端口已不再转发）。accept 使用条目身份计数。
        listener.newConnectionHandler = { [weak self, weak entry] connection in
            guard let self, let entry else {
                connection.cancel()
                return
            }
            Task { await self.accept(connection, entry: entry) }
        }
        do {
            try await waitReady(listener, port: config.listenPort)
        } catch {
            // 绑定失败（常见于端口被占用）：撤销登记，避免 list() 谎报在听。
            // 只回滚本次 add 创建的条目：等待期间同端口可能已被 remove 后
            // 重新 add，按身份移除才不会误删新条目。
            if entries[config.listenPort] === entry {
                entries.removeValue(forKey: config.listenPort)
            }
            listener.cancel()
            throw error
        }
    }

    public func remove(port: UInt16) async {
        guard let entry = entries.removeValue(forKey: port) else { return }
        entry.listener.cancel()
    }

    public func list() async -> [ForwardStatus] {
        entries.values.sorted { $0.config.listenPort < $1.config.listenPort }.map {
            ForwardStatus(listenPort: $0.config.listenPort, machine: $0.config.machine,
                          dialAddr: $0.config.dialAddr, activeConnections: $0.active.count)
        }
    }

    public func stop() async {
        for entry in entries.values { entry.listener.cancel() }
        entries.removeAll()
    }

    private func accept(_ connection: NWConnection, entry: Entry) async {
        entry.active.increment()
        defer { entry.active.decrement() }
        do {
            let channel = try await opener.openForward(machine: entry.config.machine,
                                                       dialAddr: entry.config.dialAddr)
            await ForwardBridge.run(connection: connection, channel: channel)
        } catch {
            connection.cancel()
        }
    }

    /// 等监听真正就绪再返回：NWListener 的绑定错误是异步上报的，
    /// 不等会静默地"成功"登记一个没在听的端口。
    private func waitReady(_ listener: NWListener, port: UInt16) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let gate = ResumeGate(cont)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    gate.resume(with: .success(()))
                case .failed:
                    gate.resume(with: .failure(ForwardManagerError.portInUse(port)))
                case .cancelled:
                    // remove()/stop() 与 add() 竞争：立即结束等待，不空耗超时。
                    gate.resume(with: .failure(ForwardManagerError.portInUse(port)))
                default:
                    break
                }
            }
            listener.start(queue: DispatchQueue(label: "ada.local.forward.\(port)"))
            Task {
                try? await Task.sleep(for: .seconds(5))
                gate.resume(with: .failure(ForwardManagerError.portInUse(port)))
            }
        }
    }
}

/// 只允许恢复一次 continuation（状态回调与超时任务可能竞争）。
private final class ResumeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(_ continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
    }

    func resume(with result: Result<Void, Error>) {
        lock.lock()
        guard let cont = continuation else { lock.unlock(); return }
        continuation = nil
        lock.unlock()
        cont.resume(with: result)
    }
}

/// 把已接受的本地 TCP 连接桥接到协议通道（语义对齐 AgentMac/Forward.swift）：
/// - 通道 → TCP：读到 EOF 后发送 FIN（半关闭，仍可接收回声）；读到 `CloseError`
///   记为对端关闭并取消连接。
/// - TCP → 通道：读到 EOF 后以 NORMAL 关闭通道；读错误若因对端 CLOSE 触发
///   （`peerClosed`）按 NORMAL 收尾，否则以 PROTOCOL_VIOLATION 关闭、取消连接
///   并排空通道读侧。
/// - 两个方向都结束后才返回。
enum ForwardBridge {
    static func run(connection: NWConnection, channel: Channel) async {
        connection.start(queue: .global())
        // peerClosed 标记连接是被对端 CLOSE 间接关闭的：此时 TCP→通道方向
        // 读到的错误属正常收尾，不能误报 PROTOCOL_VIOLATION。
        let peerClosed = AtomicFlag()
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                // 通道 → TCP
                while true {
                    do {
                        guard let chunk = try await channel.read() else { break }
                        try await send(connection, chunk)
                    } catch {
                        // 读端错误（含 CloseError）：连接已不可用，必须真关，
                        // 否则 TCP→通道方向的 receive 可能永久阻塞。
                        if error is CloseError { peerClosed.set() }
                        connection.cancel()
                        return
                    }
                }
                // 通道干净 EOF：向 TCP 发 FIN，半关闭写方向。
                try? await sendFinal(connection)
            }
            group.addTask {
                // TCP → 通道
                do {
                    while let chunk = try await receive(connection) {
                        if chunk.isEmpty { continue }
                        try await channel.write(chunk)
                    }
                    await channel.close()
                } catch {
                    // 排空通道读侧：半关闭纪律允许对端在本端 CLOSE 后继续发完
                    // 在途数据；无人读则其流控 Write 永久挂起。
                    if peerClosed.get {
                        await channel.close()
                    } else {
                        // 上游 TCP 读错误（对端 reset 等）：协议 v1 无专用错误码，
                        // 以 PROTOCOL_VIOLATION 作通用异常关闭。
                        await channel.close(reason: .protocolViolation)
                        connection.cancel() // 唤醒通道→TCP 方向
                    }
                    drain(channel)
                }
            }
            await group.waitForAll()
        }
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

/// 跨任务共享的一次性标记。
final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var get: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
