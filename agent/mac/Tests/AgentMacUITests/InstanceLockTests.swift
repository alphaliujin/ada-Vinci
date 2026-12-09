import XCTest
@testable import AgentMacUI

final class InstanceLockTests: XCTestCase {
    func testSecondAcquisitionFailsUntilReleased() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-lock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("agent-mac.lock").path

        let first = try InstanceLock.acquire(path: path)
        XCTAssertThrowsError(try InstanceLock.acquire(path: path)) { error in
            XCTAssertEqual(error as? InstanceLockError, .alreadyRunning)
        }
        first.release()

        // 释放后可重新获取（flock 随 fd 关闭释放，不留下陈旧锁）。
        let second = try InstanceLock.acquire(path: path)
        second.release()
        second.release() // 幂等
    }
}
