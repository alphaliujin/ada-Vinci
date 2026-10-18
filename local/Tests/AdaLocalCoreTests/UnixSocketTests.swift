import XCTest
@testable import AdaLocalCore

final class UnixSocketTests: XCTestCase {
    private func tempSocketPath() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ada-local-\(UUID().uuidString).sock").path
    }

    func testLineEchoAndPermissions() async throws {
        let path = tempSocketPath()
        let listener = UnixListener(path: path)
        defer { listener.stop() }
        try listener.start { handle in
            Task {
                let conn = UnixConnection(handle: handle)
                if let line = try? await conn.readLine() {
                    try? await conn.write(line + Data([0x0a]))
                }
                await conn.close()
            }
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let client = UnixConnection(handle: try connectUnixSocket(path: path))
        try await client.write(Data("hello\n".utf8))
        let line = try await client.readLine()
        XCTAssertEqual(line, Data("hello".utf8))
        await client.close()
    }

    func testMultipleLinesInOneChunk() async throws {
        let path = tempSocketPath()
        let listener = UnixListener(path: path)
        defer { listener.stop() }
        try listener.start { handle in
            Task {
                let conn = UnixConnection(handle: handle)
                while let line = try? await conn.readLine() {
                    try? await conn.write(line + Data([0x0a]))
                }
                await conn.close()
            }
        }
        let client = UnixConnection(handle: try connectUnixSocket(path: path))
        try await client.write(Data("a\nb\nc\n".utf8))
        let a = try await client.readLine()
        let b = try await client.readLine()
        let c = try await client.readLine()
        XCTAssertEqual(a, Data("a".utf8))
        XCTAssertEqual(b, Data("b".utf8))
        XCTAssertEqual(c, Data("c".utf8))
        await client.close()
    }

    func testPartialChunksReassembled() async throws {
        let path = tempSocketPath()
        let listener = UnixListener(path: path)
        defer { listener.stop() }
        try listener.start { handle in
            Task {
                let conn = UnixConnection(handle: handle)
                try? await conn.write(Data("hel".utf8))
                try? await Task.sleep(for: .milliseconds(50))
                try? await conn.write(Data("lo\n".utf8))
                await conn.close()
            }
        }
        let client = UnixConnection(handle: try connectUnixSocket(path: path))
        let line = try await client.readLine()
        XCTAssertEqual(line, Data("hello".utf8))
        await client.close()
    }

    func testStopUnlinksSocketPath() throws {
        let path = tempSocketPath()
        let listener = UnixListener(path: path)
        try listener.start { _ in }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        listener.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    /// accept 的瞬态错误（EINTR/ECONNABORTED/fd 耗尽）必须继续循环，
    /// 只有 stop() 路径的错误（EBADF/EINVAL）和未知错误才退出。
    func testAcceptErrorDisposition() {
        XCTAssertEqual(acceptErrorDisposition(EINTR), .continueImmediately)
        XCTAssertEqual(acceptErrorDisposition(ECONNABORTED), .continueImmediately)
        XCTAssertEqual(acceptErrorDisposition(EMFILE), .retryLater)
        XCTAssertEqual(acceptErrorDisposition(ENFILE), .retryLater)
        XCTAssertEqual(acceptErrorDisposition(EBADF), .stop)
        XCTAssertEqual(acceptErrorDisposition(EINVAL), .stop)
        XCTAssertEqual(acceptErrorDisposition(ENOTSOCK), .stop, "未知错误不应重试")
    }
}
