import XCTest
@testable import AdaTransport

final class BackoffTests: XCTestCase {
    func testDoublesAndCaps() {
        var b = Backoff(base: .seconds(1), max: .seconds(5), jitter: 0)
        XCTAssertEqual(b.next(), .seconds(1))
        XCTAssertEqual(b.next(), .seconds(2))
        XCTAssertEqual(b.next(), .seconds(4))
        XCTAssertEqual(b.next(), .seconds(5))
        XCTAssertEqual(b.next(), .seconds(5))
        b.reset()
        XCTAssertEqual(b.next(), .seconds(1))
    }
}
