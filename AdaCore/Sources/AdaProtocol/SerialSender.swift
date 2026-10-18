import Foundation

actor SerialSender {
    private struct Pending {
        let data: Data
        let continuation: CheckedContinuation<Void, Error>
    }

    private let transport: Transport
    private var queue: [Pending] = []
    private var draining = false
    private var failure: Error?

    init(_ transport: Transport) { self.transport = transport }

    func send(_ data: Data) async throws {
        if let failure { throw failure }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.append(Pending(data: data, continuation: cont))
            if !draining {
                draining = true
                Task { await self.drain() }
            }
        }
    }

    private func drain() async {
        while !queue.isEmpty {
            let item = queue.removeFirst()
            if let failure {
                item.continuation.resume(throwing: failure)
                continue
            }
            do {
                try await transport.send(item.data)
                item.continuation.resume()
            } catch {
                failure = error
                item.continuation.resume(throwing: error)
                for pending in queue {
                    pending.continuation.resume(throwing: error)
                }
                queue.removeAll()
            }
        }
        draining = false
    }
}
