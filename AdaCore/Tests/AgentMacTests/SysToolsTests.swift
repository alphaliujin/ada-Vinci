import XCTest
@testable import AgentMac

final class FakeCollector: SystemCollector, @unchecked Sendable {
    var processes: [ProcessEntry] = [ProcessEntry(pid: 42, name: "demo", cpu: 1.5, memBytes: 2048)]
    var info = SystemInfoEntry(os: "macos", arch: "arm64", hostname: "test-host",
                               loadAvg: [0.1, 0.2, 0.3], uptimeSec: 123)
    var killError: Error?
    private(set) var killedPIDs: [Int32] = []

    func listProcesses() async throws -> [ProcessEntry] { processes }
    func killProcess(pid: Int32) async throws {
        killedPIDs.append(pid)
        if let killError { throw killError }
    }
    func systemInfo() async throws -> SystemInfoEntry { info }
}

final class SysToolsTests: XCTestCase {
    private func call(_ tool: String, _ args: [String: Any], collector: SystemCollector) async throws -> [String: Any] {
        var registry = ToolRegistry()
        registerSystemTools(&registry, collector: collector)
        guard let t = registry.tool(named: tool) else { throw RPCError(code: -32602, message: "no tool") }
        let (_, ch) = try await makeMCPChannel(registry: ToolRegistry())
        let context = ToolContext(channel: ch, notifications: NDJSONWriter(channel: ch))
        return try await t.run(try JSONSerialization.data(withJSONObject: args), context)
    }

    func testProcessListShape() async throws {
        let result = try await call("process_list", [:], collector: FakeCollector())
        let procs = result["processes"] as! [[String: Any]]
        XCTAssertEqual(procs[0]["pid"] as? Int, 42)
        XCTAssertEqual(procs[0]["name"] as? String, "demo")
        XCTAssertEqual(procs[0]["cpu"] as? Double, 1.5)
        XCTAssertEqual(procs[0]["memBytes"] as? Int, 2048)
    }

    func testProcessKillErrors() async throws {
        let ok = FakeCollector()
        let killed = try await call("process_kill", ["pid": 42], collector: ok)
        XCTAssertEqual(killed["killed"] as? Bool, true)
        XCTAssertEqual(ok.killedPIDs, [42])

        let missing = FakeCollector()
        missing.killError = SystemToolError.notFound
        do {
            _ = try await call("process_kill", ["pid": 42], collector: missing)
            XCTFail("应 -32003")
        } catch let e as RPCError { XCTAssertEqual(e.code, -32003) }

        do {
            _ = try await call("process_kill", ["pid": 0], collector: ok)
            XCTFail("应 -32602")
        } catch let e as RPCError { XCTAssertEqual(e.code, -32602) }
    }

    func testProcessKillRejectsInvalidPIDs() async throws {
        // 布尔/小数/64 位溢出曾被 NSNumber.int32Value 静默截断成合法 pid；
        // 现在必须统一 -32602，且绝不能到达 collector.killProcess。
        let invalidArgs: [[String: Any]] = [
            ["pid": true],
            ["pid": 1.9],
            ["pid": 4_294_967_338],
            ["pid": -1],
            [:],
        ]
        for args in invalidArgs {
            let collector = FakeCollector()
            do {
                _ = try await call("process_kill", args, collector: collector)
                XCTFail("应 -32602: \(args)")
            } catch let e as RPCError {
                XCTAssertEqual(e.code, -32602, "\(args)")
            }
            XCTAssertTrue(collector.killedPIDs.isEmpty, "非法 pid 不得到达 kill: \(args)")
        }
    }

    func testSystemInfoShape() async throws {
        let result = try await call("system_info", [:], collector: FakeCollector())
        XCTAssertEqual(result["os"] as? String, "macos")
        XCTAssertEqual(result["arch"] as? String, "arm64")
        XCTAssertEqual(result["hostname"] as? String, "test-host")
        XCTAssertEqual((result["loadAvg"] as? [Double])?.count, 3)
        XCTAssertEqual(result["uptimeSec"] as? Int, 123)
    }

    func testSystemKeepAwakeUnsupportedStub() async throws {
        var registry = ToolRegistry()
        registerSystemTools(&registry, collector: FakeCollector())
        let tool = try XCTUnwrap(registry.tool(named: "system_keep_awake"))
        let schema = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(tool.schemaJSON.utf8)) as? [String: Any])
        XCTAssertEqual(schema["required"] as? [String], ["action"])
        let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
        XCTAssertEqual((properties["action"] as? [String: Any])?["enum"] as? [String],
                       ["on", "off", "status", "wake"])

        for args in [["action": "status"], ["action": "on", "durationSec": 60]] {
            do {
                _ = try await call("system_keep_awake", args, collector: FakeCollector())
                XCTFail("macOS stub 应抛出不支持错误: \(args)")
            } catch let e as RPCError {
                XCTAssertEqual(e.code, -32603)
                XCTAssertTrue(e.message.contains("仅 Windows agent 支持"), "\(e)")
            }
        }
    }

    func testDarwinCollectorRealProcess() async throws {
        let collector = DarwinSystemCollector()
        let procs = try await collector.listProcesses()
        XCTAssertTrue(procs.contains { $0.pid == getpid() }, "进程列表应包含当前进程")
        let info = try await collector.systemInfo()
        XCTAssertEqual(info.os, "macos")
        XCTAssertTrue(["arm64", "amd64"].contains(info.arch), "arch 应为 arm64/amd64: \(info.arch)")
        XCTAssertFalse(info.hostname.isEmpty)
        XCTAssertGreaterThan(info.uptimeSec, 0)

        let sleep = Process()
        sleep.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleep.arguments = ["30"]
        try sleep.run()
        defer { if sleep.isRunning { sleep.terminate() } }
        try await collector.killProcess(pid: sleep.processIdentifier)
        sleep.waitUntilExit()
        XCTAssertFalse(sleep.isRunning)
        do {
            try await collector.killProcess(pid: sleep.processIdentifier)
            XCTFail("已结束 pid 应报 notFound")
        } catch SystemToolError.notFound {
        }
    }
}
