import XCTest
@testable import AdaProtocol
@testable import AdaAgent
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
}
