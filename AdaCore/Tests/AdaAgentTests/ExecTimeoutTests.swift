import XCTest
@testable import AdaProtocol
@testable import AdaAgent
import TestSupport

final class ExecTimeoutTests: XCTestCase {
    // MARK: - 超时 / 取消

    func testTimeoutKillsProcessGroup() async throws {
        let (client, ch, reader) = try await openChannel()
        addTeardownBlock { await client.close() }
        try await sendJSON(ch, ["jsonrpc": "2.0", "id": 2, "method": "tools/call",
                                "params": ["name": "exec", "arguments": [
                                    "command": "sh", "args": ["-c", "sleep 30783 & wait"], "timeoutMs": 200,
                                ]]])
        let response = try await readUntilResponse(reader)
        let error = response["error"] as? [String: Any]
        XCTAssertEqual(error?["code"] as? Int, -32001)
        XCTAssertTrue((error?["message"] as? String ?? "").contains("超时"))
        try await Task.sleep(for: .milliseconds(300))
        let ps = try runPS()
        XCTAssertFalse(ps.contains("sleep 30783"), "超时后仍有残留子进程")
    }

    func testCancellationKillsProcessGroup() async throws {
        let (client, ch, reader) = try await openChannel()
        addTeardownBlock { await client.close() }
        try await sendJSON(ch, ["jsonrpc": "2.0", "id": 2, "method": "tools/call",
                                "params": ["name": "exec", "arguments": [
                                    "command": "sh", "args": ["-c", "sleep 30784 & wait"],
                                ]]])
        // 等 MCPServer 注册 inFlight 并真正启动子进程后再发取消。
        try await Task.sleep(for: .milliseconds(200))
        try await sendJSON(ch, ["jsonrpc": "2.0", "method": "notifications/cancelled",
                                "params": ["requestId": 2]])
        let response = try await readUntilResponse(reader)
        let error = response["error"] as? [String: Any]
        XCTAssertEqual(error?["code"] as? Int, -32001)
        XCTAssertTrue((error?["message"] as? String ?? "").contains("已取消"))
        try await Task.sleep(for: .milliseconds(300))
        let ps = try runPS()
        XCTAssertFalse(ps.contains("sleep 30784"), "取消后仍有残留子进程")
    }

    // MARK: - 截断

    func testOutputTruncation() async throws {
        let options = ExecOptions(maxOutputBytes: 1024, readGrace: .seconds(1))
        let (client, ch, reader) = try await openChannel(registry: execRegistry(options))
        addTeardownBlock { await client.close() }
        try await sendJSON(ch, ["jsonrpc": "2.0", "id": 2, "method": "tools/call",
                                "params": ["name": "exec", "arguments": [
                                    "command": "sh", "args": ["-c", "yes A | head -c 4096"],
                                ]]])
        var result: [String: Any] = [:]
        var stdout = Data()
        while true {
            let message = try await reader.readLine()
            if let method = message["method"] as? String, method == "ada/stdout" {
                let b64 = (message["params"] as? [String: Any])?["data"] as? String ?? ""
                stdout.append(Data(base64Encoded: b64) ?? Data())
            } else if message["id"] != nil {
                result = message["result"] as? [String: Any] ?? [:]
                break
            }
        }
        XCTAssertEqual(result["truncated"] as? Bool, true)
        XCTAssertEqual(result["exitCode"] as? Int, 0, "截断后仍应运行到自然退出")
        XCTAssertEqual(stdout.count, 1024, "超过预算的输出不应继续发送")
    }

    // MARK: - 自然退出与超时/取消的竞态

    /// 极短超时（1ms）与 `true` 的自然退出几乎同时发生：
    /// 结果只能是二选一 —— 超时错误，或正常的 exitCode=0，不能出现混合状态。
    func testShortTimeoutOnQuickExitIsConsistent() async throws {
        let (client, ch, reader) = try await openChannel()
        addTeardownBlock { await client.close() }
        for id in 2...11 {
            try await sendJSON(ch, ["jsonrpc": "2.0", "id": id, "method": "tools/call",
                                    "params": ["name": "exec", "arguments": [
                                        "command": "true", "timeoutMs": 1,
                                    ]]])
            let response = try await readUntilResponse(reader)
            if let error = response["error"] as? [String: Any] {
                XCTAssertEqual(error["code"] as? Int, -32001)
                XCTAssertTrue((error["message"] as? String ?? "").contains("超时"))
            } else {
                let result = response["result"] as? [String: Any] ?? [:]
                XCTAssertEqual(result["exitCode"] as? Int, 0)
                XCTAssertEqual(result["truncated"] as? Bool, false)
            }
        }
    }

    /// pid 复用回归（Task 7 review 的遗留问题）：
    /// 子进程自然退出且已被 waitpid 回收后，迟到的取消不得再调用 kill(-pid)，
    /// 更不得把自然退出伪装成取消错误。这里用后台孙进程占住管道，
    /// 让 runExec 在宽限排空阶段停留，等待取消落在「已回收」之后。
    func testLateCancellationAfterNaturalExitKeepsResult() async throws {
        let options = ExecOptions(readGrace: .seconds(1))
        let tool = try XCTUnwrap(execRegistry(options).tool(named: "exec"))
        let (client, ch) = try await makeMCPChannel(registry: ToolRegistry())
        addTeardownBlock { await client.close() }
        let context = ToolContext(channel: ch, notifications: NDJSONWriter(channel: ch))
        let args = try JSONSerialization.data(withJSONObject: [
            "command": "sh",
            "args": ["-c", "sleep 2 & exit 0 # late-cancel-marker-30785"],
        ])
        let task = Task { try await tool.run(args, context) }

        // 轮询 ps 直到 sh 从进程表消失（已被回收），再留出时间进入宽限排空。
        var shellGone = false
        for _ in 0..<200 {
            if !(try runPS().contains("late-cancel-marker-30785")) {
                shellGone = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(shellGone, "sh 应已自然退出")
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        let result = try await task.value
        XCTAssertEqual(result["exitCode"] as? Int, 0, "自然退出的退出码不应被取消覆盖")
        XCTAssertEqual(result["truncated"] as? Bool, false)
    }

    // MARK: - 回收 / 杀树状态机（pid 复用回归）

    /// 进程已被 waitpid 回收后不得再 kill(-pid)：该 pid 可能已被系统复用。
    func testKillIfRunningRefusesAfterReap() throws {
        let spawned = try spawnShell(commandLine: "true", cwd: nil, env: [:])
        let state = ProcessReapState()
        XCTAssertEqual(state.waitAndReap(spawned.pid), 0)
        XCTAssertFalse(state.killIfRunning(spawned.pid, reason: .timeout))
        XCTAssertEqual(state.reason, .none)
        spawned.stdout.closeFile()
        spawned.stderr.closeFile()
    }

    /// 回收前杀树成功；终止原因只记录第一个赢家。
    func testKillIfRunningKillsRunningProcess() throws {
        let spawned = try spawnShell(commandLine: "sleep 30786", cwd: nil, env: [:])
        let state = ProcessReapState()
        XCTAssertTrue(state.killIfRunning(spawned.pid, reason: .timeout))
        XCTAssertEqual(state.waitAndReap(spawned.pid), -9, "应返回 SIGKILL 对应的负信号值")
        XCTAssertEqual(state.reason, .timeout)
        XCTAssertFalse(state.killIfRunning(spawned.pid, reason: .cancelled), "已回收后不得再次杀树")
        XCTAssertEqual(state.reason, .timeout, "先到的超时原因不应被后来的取消覆盖")
        spawned.stdout.closeFile()
        spawned.stderr.closeFile()
    }

    // MARK: - helpers

    private func openChannel(registry: ToolRegistry? = nil) async throws -> (Session, Channel, ChannelLineReader) {
        let (client, ch) = try await makeMCPChannel(registry: registry ?? execRegistry())
        let reader = ChannelLineReader(ch)
        try await sendJSON(ch, ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [:]])
        _ = try await reader.readLine()
        return (client, ch, reader)
    }

    private func runPS() throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-eo", "pid=,command="]
        let pipe = Pipe(); p.standardOutput = pipe
        try p.run()
        // 先读到 EOF（写端随子进程退出关闭）再 waitUntilExit：
        // 本机 ps 输出约 200 KiB，超过 64 KiB 管道缓冲，反过来会互相等待死锁。
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
