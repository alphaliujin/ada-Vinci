import Foundation
import Darwin
import AdaProtocol
@testable import AdaLocalCore

// PipeTransport: 与 AdaCore TestSupport 等价的极简内存传输。
public actor PipeTransport: Transport {
    private var queue: [Data] = []
    private var waiter: CheckedContinuation<Data, Error>?
    private var closed = false
    private weak var peer: PipeTransport?

    public init() {}

    public static func pair() async -> (PipeTransport, PipeTransport) {
        let a = PipeTransport(), b = PipeTransport()
        await a.setPeer(b); await b.setPeer(a)
        return (a, b)
    }
    private func setPeer(_ p: PipeTransport) { peer = p }

    public func send(_ data: Data) async throws {
        guard !closed, let peer else { throw TransportError.closed }
        await peer.enqueue(data)
    }
    private func enqueue(_ data: Data) {
        guard !closed else { return }
        if let waiter { self.waiter = nil; waiter.resume(returning: data) }
        else { queue.append(data) }
    }
    public func receive() async throws -> Data {
        if !queue.isEmpty { return queue.removeFirst() }
        if closed { throw TransportError.closed }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }
    public func close() async {
        guard !closed else { return }
        closed = true; queue.removeAll()
        waiter?.resume(throwing: TransportError.closed); waiter = nil
        await peer?.closeFromPeer()
    }
    private func closeFromPeer() {
        guard !closed else { return }
        closed = true; queue.removeAll()
        waiter?.resume(throwing: TransportError.closed); waiter = nil
    }
}

/// 有界邮箱：假 relay 收到的 OPEN 负载交给测试线程断言。
public actor PayloadBox {
    private var items: [Data] = []
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Data?, Never>)] = []

    public init() {}

    public func put(_ data: Data) {
        if waiters.isEmpty {
            items.append(data)
        } else {
            let (_, continuation) = waiters.removeFirst()
            continuation.resume(returning: data)
        }
    }

    /// 取一条负载；超时返回 nil（避免测试无限挂起）。
    public func take(timeout: Duration = .seconds(2)) async -> Data? {
        if !items.isEmpty { return items.removeFirst() }
        let id = UUID()
        return await withCheckedContinuation { continuation in
            waiters.append((id, continuation))
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.expire(id)
            }
        }
    }

    private func expire(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let (_, continuation) = waiters.remove(at: index)
        continuation.resume(returning: nil)
    }
}

/// 脚本化 relay：以 acceptor 角色接受 client 的 register 与 OPEN。
/// OPEN 不走 EVENT 通道，只能经 acceptor handler 取得，故由 PayloadBox 转交。
public actor ScriptedRelay {
    private let session: Session
    private let opens: PayloadBox

    public init(transport: Transport) {
        let box = PayloadBox()
        self.opens = box
        self.session = Session(transport: transport, role: .acceptor, handler: { _, payload in
            await box.put(payload)
        })
    }

    /// 等待 register 事件并解码；超时或非事件返回 nil。
    public func nextRegister(timeout: Duration = .seconds(2)) async -> RegisterEvent? {
        switch await session.nextEvent(timeout: timeout) {
        case .event(let data):
            return try? JSONDecoder().decode(RegisterEvent.self, from: data)
        default:
            return nil
        }
    }

    public func sendRegistered() async throws {
        try await session.sendEvent(Data(#"{"type":"registered","protoVersion":1,"attached":false}"#.utf8))
    }

    /// 等待下一条 OPEN 并解析负载；超时返回 nil。
    public func nextOpen(timeout: Duration = .seconds(2)) async throws -> OpenPayload? {
        guard let data = await opens.take(timeout: timeout) else { return nil }
        return try OpenPayload(json: data)
    }

    public func close() async { await session.close() }
}

/// ScriptedMCPAgent：在一个 exec 通道上响应 initialize 与 tools/call。
/// 可选延迟工具响应；记录收到的请求方法、tools/call 请求 ID、是否出现调用并发，
/// 以及 notifications/cancelled 携带的 requestId，供串行化与取消转发测试断言。
public final class ScriptedMCPAgent: @unchecked Sendable {
    public let result: [String: Any]
    public let notifications: [(String, Data)]
    public let initDelay: Duration
    public let callDelay: Duration
    /// 收到 ping 时以 unknownMachine 关闭通道（模拟机器已离线）。
    public let closeOnPing: Bool

    private let lock = NSLock()
    private var methods: [String] = []
    private var toolCalls: [Int] = []
    private var cancelled: [Int] = []
    private var responsesSent = 0
    private var overlapping = false

    public init(result: [String: Any] = ["exitCode": 0, "truncated": false],
                notifications: [(String, Data)] = [],
                initDelay: Duration = .zero,
                callDelay: Duration = .zero,
                closeOnPing: Bool = false) {
        self.result = result
        self.notifications = notifications
        self.initDelay = initDelay
        self.callDelay = callDelay
        self.closeOnPing = closeOnPing
    }

    /// 已收到的请求方法（不含取消通知）。
    public var receivedMethods: [String] { withLock { methods } }

    /// 已收到的 tools/call 请求 ID（按到达顺序）。
    public var toolCallIDs: [Int] { withLock { toolCalls } }

    /// 已收到的 notifications/cancelled 请求 ID。
    public var cancelledRequestIDs: [Int] { withLock { cancelled } }

    /// 上一响应尚未发出时又收到 tools/call，即客户端未串行化。
    public var sawOverlappingToolCalls: Bool { withLock { overlapping } }

    public func serve(_ ch: Channel) async {
        await serveLoop(ch)
        await ch.close()
    }

    private func serveLoop(_ ch: Channel) async {
        var buffer = Data()
        while true {
            let line: Data
            do { line = try await readLine(ch, buffer: &buffer) }
            catch { return }
            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let method = object["method"] as? String else { continue }
            let id = object["id"]
            if method == "notifications/cancelled" {
                if let params = object["params"] as? [String: Any],
                   let requestID = (params["requestId"] as? NSNumber)?.intValue {
                    withLock { cancelled.append(requestID) }
                }
                continue
            }
            withLock { methods.append(method) }
            if method == "initialize" {
                if initDelay > .zero { try? await Task.sleep(for: initDelay) }
                try? await writeLine(ch, ["jsonrpc": "2.0", "id": id ?? NSNull(),
                                          "result": ["protocolVersion": "2025-06-18"]])
            } else if method == "tools/call" {
                if let requestID = (id as? NSNumber)?.intValue {
                    withLock {
                        // 串行客户端只会在上一响应发出后才发下一请求；响应未发出
                        // 就收到新请求，说明发生并发。
                        if responsesSent < toolCalls.count { overlapping = true }
                        toolCalls.append(requestID)
                    }
                }
                for (notificationMethod, data) in notifications {
                    try? await writeLine(ch, ["jsonrpc": "2.0", "method": notificationMethod,
                                              "params": ["data": data.base64EncodedString()]])
                }
                let agent = self
                let delay = callDelay
                let responseResult = result
                let responseID: Any = id ?? NSNull()
                Task {
                    if delay > .zero { try? await Task.sleep(for: delay) }
                    // 先记响应再写出：并发检测不依赖跨端调度时序。
                    agent.withLock { agent.responsesSent += 1 }
                    try? await writeLine(ch, ["jsonrpc": "2.0", "id": responseID, "result": responseResult])
                }
            } else if method == "ping" {
                if closeOnPing {
                    await ch.close(reason: .unknownMachine)
                    return
                }
                try? await writeLine(ch, ["jsonrpc": "2.0", "id": id ?? NSNull(), "result": [:]])
            }
        }
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func readLine(_ ch: Channel, buffer: inout Data) async throws -> Data {
        while true {
            if let index = buffer.firstIndex(of: 0x0a) {
                let line = Data(buffer[..<index])
                buffer.removeSubrange(...index)
                if line.isEmpty { continue }
                return line
            }
            guard let chunk = try await ch.read() else { throw MachineSessionError.closed }
            buffer.append(chunk)
        }
    }

    private func writeLine(_ ch: Channel, _ object: [String: Any]) async throws {
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0a)
        try await ch.write(data)
    }
}

// MARK: - POSIX TCP 工具

/// 由内核分配一个当前空闲的回环 TCP 端口（bind(0) 后立即释放）。
public func freeTCPPort() throws -> UInt16 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw UnixSocketError.systemCall("socket", errno) }
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    addr.sin_port = 0
    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard rc == 0 else { throw UnixSocketError.systemCall("bind", errno) }
    var out = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let got = withUnsafeMutablePointer(to: &out) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(fd, $0, &len)
        }
    }
    guard got == 0 else { throw UnixSocketError.systemCall("getsockname", errno) }
    return UInt16(bigEndian: out.sin_port)
}

/// 连接到 IPv4 地址（host 接受点分十进制字面量，如 "127.0.0.1"）。
public func connectTCP(host: String, port: UInt16) throws -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw UnixSocketError.systemCall("socket", errno) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr(host)
    addr.sin_port = port.bigEndian
    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard rc == 0 else { let e = errno; close(fd); throw UnixSocketError.systemCall("connect", e) }
    return fd
}

public func writeAll(_ fd: Int32, _ data: Data) throws {
    try data.withUnsafeBytes { raw in
        var offset = 0
        while offset < raw.count {
            let n = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
            if n <= 0 { throw UnixSocketError.systemCall("write", errno) }
            offset += n
        }
    }
}

public func readExactly(_ fd: Int32, _ count: Int) throws -> Data {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: count)
    while data.count < count {
        let n = read(fd, &buffer, count - data.count)
        if n <= 0 { throw UnixSocketError.systemCall("read", errno) }
        data.append(buffer, count: n)
    }
    return data
}

actor FakeRelay: RelayControlling {
    private let state: RelayState
    init(state: RelayState = .connected) { self.state = state }
    func run() async {}
    func stop() async {}
    func status() async -> RelayStatus { RelayStatus(state: state) }
    func openExec(machine: String) async throws -> Channel {
        throw RelayConnectionError.notConnected
    }
    func openForward(machine: String, dialAddr: String) async throws -> Channel {
        throw RelayConnectionError.notConnected
    }
}

/// 与 LocalMCPServerTests 中的 FakeRouter 区分：Daemon 装配测试用的无状态路由。
actor FakeDaemonRouter: MachineRouting {
    private(set) var refreshCount = 0
    func resetRefreshCount() { refreshCount = 0 }
    func call(machine: String, token: UUID, tool: String, arguments: Data,
              onOutput: (@Sendable (String, Data) -> Void)?) async throws -> Data {
        throw MachineSessionError.unknownMachine
    }
    func cancel(machine: String, token: UUID) async {}
    func statuses(machines: [String]) async -> [MachineStatus] {
        machines.map { MachineStatus(name: $0, state: .online, channels: 0) }
    }
    func refresh(machines: [String]) async { refreshCount += 1 }
    func reapIdle() async {}
}

final class FakeForwarder: ForwardManaging, @unchecked Sendable {
    var configs: [ForwardConfig] = []
    func start(_ configs: [ForwardConfig]) async throws { self.configs = configs }
    func add(_ config: ForwardConfig) async throws {
        if configs.contains(where: { $0.listenPort == config.listenPort }) {
            throw ForwardManagerError.portInUse(config.listenPort)
        }
        configs.append(config)
    }
    func remove(port: UInt16) async { configs.removeAll { $0.listenPort == port } }
    func list() async -> [ForwardStatus] {
        configs.map { ForwardStatus(listenPort: $0.listenPort, machine: $0.machine,
                                    dialAddr: $0.dialAddr, activeConnections: 0) }
    }
    func stop() async { configs.removeAll() }
}

/// FakeOpening：实现 RelayOpening，在 client 侧 PipeTransport 上为每次调用
/// 创建一个 initiator Session 并打开对应通道。
public final class FakeOpening: RelayOpening, @unchecked Sendable {
    private let transport: Transport

    public init(transport: Transport) { self.transport = transport }

    public func openExec(machine: String) async throws -> Channel {
        let session = Session(transport: transport, role: .initiator, handler: nil)
        return try await session.openChannel(try OpenPayload(type: .exec, target: machine).json())
    }

    public func openForward(machine: String, dialAddr: String) async throws -> Channel {
        let session = Session(transport: transport, role: .initiator, handler: nil)
        return try await session.openChannel(
            try OpenPayload(type: .tcpForward, target: machine, dialAddr: dialAddr).json())
    }
}
