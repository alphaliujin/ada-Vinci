import Foundation
import AdaProtocol

public actor PipeTransport: Transport {
    private var queue: [Data] = []
    private var waiter: CheckedContinuation<Data, Error>?
    private var closed = false
    private weak var peer: PipeTransport?

    public init() {}

    public static func pair() async -> (PipeTransport, PipeTransport) {
        let a = PipeTransport(), b = PipeTransport()
        await a.setPeer(b)
        await b.setPeer(a)
        return (a, b)
    }

    private func setPeer(_ p: PipeTransport) { peer = p }

    public func send(_ data: Data) async throws {
        guard !closed, let peer else { throw TransportError.closed }
        await peer.enqueue(data)
    }

    private func enqueue(_ data: Data) {
        guard !closed else { return }
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: data)
        } else {
            queue.append(data)
        }
    }

    public func receive() async throws -> Data {
        if !queue.isEmpty { return queue.removeFirst() }
        if closed { throw TransportError.closed }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    public func close() async {
        guard !closed else { return }
        closed = true
        queue.removeAll()
        waiter?.resume(throwing: TransportError.closed)
        waiter = nil
        await peer?.closeFromPeer()
    }

    private func closeFromPeer() {
        guard !closed else { return }
        closed = true
        queue.removeAll()
        waiter?.resume(throwing: TransportError.closed)
        waiter = nil
    }
}
