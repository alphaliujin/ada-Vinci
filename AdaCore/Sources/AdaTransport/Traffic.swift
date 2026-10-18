import Foundation
import AdaProtocol

public actor TrafficStats {
    public private(set) var bytesIn: Int64 = 0
    public private(set) var bytesOut: Int64 = 0

    public init() {}

    public func addIn(_ count: Int) { bytesIn += Int64(count) }
    public func addOut(_ count: Int) { bytesOut += Int64(count) }
    public func snapshot() -> (Int64, Int64) { (bytesIn, bytesOut) }
}

public final class CountingTransport: Transport, @unchecked Sendable {
    private let inner: Transport
    private let stats: TrafficStats

    public init(_ inner: Transport, stats: TrafficStats) {
        self.inner = inner
        self.stats = stats
    }

    public func send(_ data: Data) async throws {
        try await inner.send(data)
        await stats.addOut(data.count)
    }

    public func receive() async throws -> Data {
        let data = try await inner.receive()
        await stats.addIn(data.count)
        return data
    }

    public func close() async { await inner.close() }
}
