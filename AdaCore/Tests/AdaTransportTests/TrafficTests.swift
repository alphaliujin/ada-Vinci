import XCTest
@testable import AdaTransport
@testable import AdaProtocol
import TestSupport

final class TrafficTests: XCTestCase {
    func testCountsSuccessfulSendAndReceive() async throws {
        let (a, b) = await PipeTransport.pair()
        let stats = TrafficStats()
        let counting = CountingTransport(a, stats: stats)

        try await counting.send(Data(repeating: 0x41, count: 10))
        _ = try await b.receive()
        try await b.send(Data(repeating: 0x42, count: 7))
        let received = try await counting.receive()

        XCTAssertEqual(received.count, 7)
        let (bytesIn, bytesOut) = await stats.snapshot()
        XCTAssertEqual(bytesIn, 7)
        XCTAssertEqual(bytesOut, 10)
    }
}
