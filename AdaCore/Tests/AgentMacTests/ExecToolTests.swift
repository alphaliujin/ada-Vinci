import XCTest
@testable import AdaProtocol
@testable import AgentMac
import TestSupport

final class ExecToolTests: XCTestCase {
    private func run(_ arguments: [String: Any], options: ExecOptions = ExecOptions()) async throws -> ([String: Any], String) {
        let (client, ch) = try await makeMCPChannel(registry: execRegistry(options))
        let reader = ChannelLineReader(ch)
        try await sendJSON(ch, ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [:]])
        _ = try await reader.readLine()
        try await sendJSON(ch, ["jsonrpc": "2.0", "id": 2, "method": "tools/call",
                                "params": ["name": "exec", "arguments": arguments]])
        var output = Data()
        while true {
            let message = try await reader.readLine()
            if let method = message["method"] as? String,
               method == "ada/stdout" || method == "ada/stderr" {
                let b64 = (message["params"] as? [String: Any])?["data"] as? String ?? ""
                if method == "ada/stdout" { output.append(Data(base64Encoded: b64) ?? Data()) }
            } else if message["id"] != nil {
                await client.close()
                return (message["result"] as? [String: Any] ?? [:], String(decoding: output, as: UTF8.self))
            }
        }
    }

    func testEchoAndExitCode() async throws {
        let (result, out) = try await run(["command": "echo", "args": ["hello"]])
        XCTAssertEqual(out, "hello\n")
        XCTAssertEqual(result["exitCode"] as? Int, 0)
        XCTAssertEqual(result["truncated"] as? Bool, false)
    }

    func testChineseOutput() async throws {
        let (_, out) = try await run(["command": "printf", "args": ["中文测试"]])
        XCTAssertEqual(out, "中文测试")
    }

    func testNonZeroExit() async throws {
        let (result, _) = try await run(["command": "sh", "args": ["-c", "exit 7"]])
        XCTAssertEqual(result["exitCode"] as? Int, 7)
    }

    func testArgsAreQuoted() async throws {
        let (_, out) = try await run(["command": "printf", "args": ["%s", "a b; echo hacked"]])
        XCTAssertEqual(out, "a b; echo hacked")
    }

    /// Go 对齐：cwd 不是已存在目录时必须在 spawn 前以 -32602 拒绝。
    func testInvalidCwdRejected() async throws {
        let (client, ch) = try await makeMCPChannel(registry: execRegistry())
        addTeardownBlock { await client.close() }
        let reader = ChannelLineReader(ch)
        try await sendJSON(ch, ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [:]])
        _ = try await reader.readLine()
        try await sendJSON(ch, ["jsonrpc": "2.0", "id": 2, "method": "tools/call",
                                "params": ["name": "exec", "arguments": [
                                    "command": "true", "cwd": "/definitely/not/exist-\(UUID().uuidString)",
                                ]]])
        let response = try await readUntilResponse(reader)
        let error = response["error"] as? [String: Any]
        XCTAssertEqual(error?["code"] as? Int, -32602)
        XCTAssertTrue((error?["message"] as? String ?? "").contains("cwd 不存在或非目录"))
    }

    /// 合法 cwd：子进程在该目录内运行（通过目录内的 marker 文件验证）。
    func testExecRunsInCwd() async throws {
        let dir = NSTemporaryDirectory() + "ada-cwd-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try Data("x".utf8).write(to: URL(fileURLWithPath: dir + "/marker"))
        let (_, out) = try await run(["command": "sh", "args": ["-c", "test -f marker && echo in-cwd"], "cwd": dir])
        XCTAssertEqual(out, "in-cwd\n")
    }
}
