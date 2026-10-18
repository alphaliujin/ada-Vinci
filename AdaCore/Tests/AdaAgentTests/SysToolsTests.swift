import XCTest
@testable import AdaAgent

final class FakeCollector: SystemCollector, @unchecked Sendable {
    var processes: [ProcessEntry] = [ProcessEntry(pid: 42, name: "demo", cpu: 1.5, memBytes: 2048)]
    var info = SystemInfoEntry(os: "macos", arch: "arm64", hostname: "test-host",
                               loadAvg: [0.1, 0.2, 0.3], uptimeSec: 123)
    var killError: Error?

    func listProcesses() async throws -> [ProcessEntry] { processes }
    func killProcess(pid: Int32) async throws { if let killError { throw killError } }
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

    func testSystemInfoShape() async throws {
        let result = try await call("system_info", [:], collector: FakeCollector())
        XCTAssertEqual(result["os"] as? String, "macos")
        XCTAssertEqual(result["arch"] as? String, "arm64")
        XCTAssertEqual(result["hostname"] as? String, "test-host")
        XCTAssertEqual((result["loadAvg"] as? [Double])?.count, 3)
        XCTAssertEqual(result["uptimeSec"] as? Int, 123)
    }

    func testDarwinCollectorRealProcess() async throws {
        let collector = DarwinSystemCollector()
        let procs = try await collector.listProcesses()
        XCTAssertTrue(procs.contains { $0.pid == getpid() }, "进程列表应包含当前进程")
        let info = try await collector.systemInfo()
        XCTAssertEqual(info.os, "macos")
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
