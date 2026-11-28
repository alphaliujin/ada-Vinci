import XCTest
@testable import AgentMac

final class LogQueueTests: XCTestCase {
    func testKeepsOnlyLatestCapacityInOrder() {
        let q = LogQueue(capacity: 3)
        q.append("a"); q.append("b"); q.append("c"); q.append("d")
        XCTAssertEqual(q.snapshot().map(\.text), ["b", "c", "d"])
    }

    func testStampsLevelAndDate() {
        let q = LogQueue()
        let before = Date()
        q.append(level: .warn, "w")
        let entry = q.snapshot()[0]
        XCTAssertEqual(entry.level, .warn)
        XCTAssertEqual(entry.text, "w")
        XCTAssertGreaterThanOrEqual(entry.date, before)
    }

    func testConcurrentAppendsAreSafe() async {
        let q = LogQueue(capacity: 2000)
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<100 {
                group.addTask { for j in 0..<10 { q.append("\(i)-\(j)") } }
            }
        }
        XCTAssertEqual(q.snapshot().count, 1000)
    }
}
