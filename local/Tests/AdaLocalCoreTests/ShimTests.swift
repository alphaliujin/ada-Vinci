import XCTest
@testable import AdaLocalCore

final class ShimTests: XCTestCase {
    func testCLIParsing() throws {
        XCTAssertEqual(try CLI.parse(["machines"]), .machines)
        XCTAssertEqual(try CLI.parse(["status"]), .status)
        XCTAssertEqual(try CLI.parse(["forward", "list"]), .forwardList)
        XCTAssertEqual(try CLI.parse(["forward", "add", "3000", "win-pc:3000"]),
                       .forwardAdd(ForwardConfig(listenPort: 3000, machine: "win-pc",
                                                 dialAddr: "127.0.0.1:3000")))
        XCTAssertEqual(try CLI.parse(["forward", "remove", "3000"]), .forwardRemove(3000))
        XCTAssertThrowsError(try CLI.parse(["forward", "add", "bad", "x"]))
        XCTAssertThrowsError(try CLI.parse(["unknown"]))
    }

    func testShimBridgesStdioToSocket() throws {
        guard let products = ProcessInfo.processInfo.environment["BUILT_PRODUCTS_DIR"] else {
            throw XCTSkip("无 BUILT_PRODUCTS_DIR")
        }
        let binary = products + "/AdaLocal.app/Contents/MacOS/AdaLocal"
        guard FileManager.default.fileExists(atPath: binary) else {
            throw XCTSkip("未找到已构建的 AdaLocal")
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ada-shim-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let socketPath = dir.appendingPathComponent("s.sock").path

        let listener = UnixListener(path: socketPath)
        defer { listener.stop() }
        let hello = expectation(description: "hello")
        try listener.start { handle in
            Task {
                let conn = UnixConnection(handle: handle)
                if let line = try? await conn.readLine(),
                   let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                   object["type"] as? String == "mcp" {
                    hello.fulfill()
                    try? await conn.writeLine(["jsonrpc": "2.0", "id": 1, "result": ["ok": true]])
                }
            }
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["mcp"]
        var env = ProcessInfo.processInfo.environment
        env["ADA_LOCAL_SOCKET"] = socketPath
        process.environment = env
        let stdoutPipe = Pipe()
        let stdinPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = Pipe()
        process.standardInput = stdinPipe
        try process.run()
        defer {
            process.terminate()
            process.waitUntilExit()
        }

        wait(for: [hello], timeout: 5)
        let output = expectation(description: "output")
        var captured = Data()
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                captured.append(data)
                if captured.contains(0x0a) { output.fulfill() }
            }
        }
        wait(for: [output], timeout: 5)
        XCTAssertTrue(String(decoding: captured, as: UTF8.self).contains("\"ok\":true"))
        try? stdinPipe.fileHandleForWriting.close()
    }
}
