import XCTest
@testable import AgentMac

final class LogQueueTests: XCTestCase {
    func testKeepsOnlyLatestCapacityInOrder() {
        let q = LogQueue(capacity: 3)
        q.append("a"); q.append("b"); q.append("c"); q.append("d")
        XCTAssertEqual(q.snapshot(), ["b", "c", "d"])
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
