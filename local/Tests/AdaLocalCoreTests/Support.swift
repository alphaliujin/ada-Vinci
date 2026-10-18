import Foundation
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
