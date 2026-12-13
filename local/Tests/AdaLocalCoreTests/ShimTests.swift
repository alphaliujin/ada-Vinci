import XCTest
import AdaProtocol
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
        XCTAssertEqual(try CLI.parse(["tokens", "list"]), .tokenList)
        XCTAssertEqual(try CLI.parse(["tokens", "add", "A-token-0123456789"]),
                       .tokenAdd("A-token-0123456789"))
        XCTAssertEqual(try CLI.parse(["tokens", "remove", "1"]), .tokenRemove(1))
        XCTAssertThrowsError(try CLI.parse(["tokens"]))
        XCTAssertThrowsError(try CLI.parse(["tokens", "add"]))
        XCTAssertThrowsError(try CLI.parse(["tokens", "remove"]))
        XCTAssertThrowsError(try CLI.parse(["tokens", "remove", "x"]))
        XCTAssertThrowsError(try CLI.parse(["tokens", "remove", "0"]))
        XCTAssertThrowsError(try CLI.parse(["forward", "add", "bad", "x"]))
        XCTAssertThrowsError(try CLI.parse(["unknown"]))
    }

    func testBuiltBinaryTokensCommandUsesCLI() throws {
        let products = ProcessInfo.processInfo.environment["BUILT_PRODUCTS_DIR"]
            ?? Bundle(for: ShimTests.self).bundleURL.deletingLastPathComponent().path
        let binary = products + "/AdaLocal.app/Contents/MacOS/AdaLocal"
        guard FileManager.default.fileExists(atPath: binary) else {
            throw XCTSkip("未找到已构建的 AdaLocal")
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ada-token-entry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let configURL = dir.appendingPathComponent("config.json")
        let cfg = LocalFileConfig(relayURL: "https://x.test", clientToken: "tok-123456",
                                  machines: ["m"], forwards: [])
        try LocalConfigStore.save(cfg, to: configURL)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["tokens", "list"]
        var env = ProcessInfo.processInfo.environment
        env["ADA_LOCAL_CONFIG"] = configURL.path
        env["ADA_LOCAL_SOCKET"] = dir.appendingPathComponent("unused.sock").path
        process.environment = env
        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = Pipe()
        try process.run()

        let finished = expectation(description: "tokens CLI exits")
        process.terminationHandler = { _ in finished.fulfill() }
        wait(for: [finished], timeout: 5)
        if process.isRunning {
            process.terminate()
            XCTFail("tokens 命令应走 CLI 并退出，而不是启动 GUI")
            return
        }
        let output = String(decoding: stdoutPipe.fileHandleForReading.readDataToEndOfFile(),
                            as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, output)
        XCTAssertTrue(output.contains("尚未导入被控端 token"), output)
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

final class LocalTokenCLITests: XCTestCase {
    private let token = "A-0123456789abcdef"

    private func makeConfigURL() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ada-token-cli-\(UUID().uuidString).json")
        let cfg = LocalFileConfig(relayURL: "https://x.test", clientToken: "tok-123456",
                                  machines: ["m"], forwards: [])
        try LocalConfigStore.save(cfg, to: url)
        return url
    }

    @discardableResult
    private func run(_ command: CLICommand, url: URL,
                     out: inout String, err: inout String) -> Int32 {
        LocalTokenCLI.run(command: command, configURL: url,
                          output: { out += $0 + "\n" },
                          errorOutput: { err += $0 + "\n" })
    }

    func testAddListRemoveRoundtrip() throws {
        let url = try makeConfigURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var out = ""
        var err = ""

        XCTAssertEqual(run(.tokenAdd(token), url: url, out: &out, err: &err), 0)
        XCTAssertEqual(err, "")
        XCTAssertEqual(try LocalConfigStore.load(from: url).machineTokens, [token])
        XCTAssertTrue(out.contains("重启 daemon"), "添加后应提示重启：\(out)")

        out = ""
        XCTAssertEqual(run(.tokenList, url: url, out: &out, err: &err), 0)
        XCTAssertTrue(out.contains("1."), "列表应包含序号：\(out)")
        XCTAssertFalse(out.contains(token), "列表不得输出 token")
        XCTAssertFalse(out.contains(MachineTokenScope.hash(token)), "列表不得输出哈希")

        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        out = ""
        XCTAssertEqual(run(.tokenRemove(1), url: url, out: &out, err: &err), 0)
        XCTAssertEqual(try LocalConfigStore.load(from: url).machineTokens, [])
        XCTAssertTrue(out.contains("重启 daemon"), "移除后应提示重启：\(out)")
    }

    func testAddRejectsInvalidAndDuplicateWithoutEchoingToken() throws {
        let url = try makeConfigURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var out = ""
        var err = ""

        XCTAssertEqual(run(.tokenAdd(token), url: url, out: &out, err: &err), 0)
        out = ""
        err = ""
        XCTAssertNotEqual(run(.tokenAdd(" \(token) "), url: url, out: &out, err: &err), 0)
        XCTAssertTrue(err.contains("已导入"), "重复 token 应被拒绝：\(err)")
        XCTAssertFalse(err.contains(token), "错误消息不得回显 token")

        out = ""
        err = ""
        XCTAssertNotEqual(run(.tokenAdd("not-a-token"), url: url, out: &out, err: &err), 0)
        XCTAssertTrue(err.contains("无效"), "非法 token 应被拒绝：\(err)")
        XCTAssertFalse(err.contains("not-a-token"), "错误消息不得回显 token")
        XCTAssertEqual(try LocalConfigStore.load(from: url).machineTokens, [token])
    }

    func testRemoveOutOfRangeFails() throws {
        let url = try makeConfigURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var out = ""
        var err = ""
        XCTAssertNotEqual(run(.tokenRemove(1), url: url, out: &out, err: &err), 0)
        XCTAssertTrue(err.contains("范围"), "越界索引应说明范围：\(err)")
    }
}
