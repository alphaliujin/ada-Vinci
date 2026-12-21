// ChatControllerAgentTests.swift
// ChatController 按会话智能体路由与 Hermes 会话启动的集成测试。

import Foundation
import XCTest
@testable import AdaControllerUI
@testable import AdaControllerCore

@MainActor
final class ChatControllerAgentTests: XCTestCase {

    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ada-chat-agent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        setenv("ADA_CONTROLLER_SUPPORT", tempDir.path, 1)
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func makeFakeHermes(in directory: URL) throws -> URL {
        let script = directory.appendingPathComponent("fake-hermes-\(UUID().uuidString).py")
        let source = #"""
        #!/usr/bin/python3
        import json, sys
        def send(obj):
            sys.stdout.write(json.dumps(obj) + "\n"); sys.stdout.flush()
        for line in sys.stdin:
            if not line.strip(): continue
            msg = json.loads(line)
            method = msg.get("method"); rid = msg.get("id"); params = msg.get("params", {})
            if rid is None: continue
            if method == "initialize":
                send({"jsonrpc":"2.0","id":rid,"result":{"protocolVersion":1}})
            elif method == "session/new":
                send({"jsonrpc":"2.0","id":rid,"result":{"sessionId":"fake-session-1",
                      "models":{"currentModelId":"fake-model"}}})
            elif method == "session/resume":
                send({"jsonrpc":"2.0","id":rid,"result":{"models":{"currentModelId":"fake-model"}}})
            elif method == "session/prompt":
                sid = params.get("sessionId", "")
                send({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":sid,
                      "update":{"sessionUpdate":"agent_message_chunk",
                                "content":{"type":"text","text":"hi"},"messageId":"m1"}}})
                send({"jsonrpc":"2.0","id":rid,"result":{"stopReason":"end_turn"}})
            else:
                send({"jsonrpc":"2.0","id":rid,"result":{}})
        """#
        try source.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: script.path)
        return script
    }

    private func makeController(logStore: LogStore? = nil) -> ChatController {
        ChatController(
            coordinator: PermissionCoordinator(),
            transcriptStore: TranscriptStore(directory: tempDir.appendingPathComponent("sessions")),
            logStore: logStore ?? LogStore(capacity: 50,
                                           fileURL: tempDir.appendingPathComponent("logs.ndjson")),
            secretStore: InMemorySecretStore())
    }

    private func makeCancelableFakeHermes(in directory: URL) throws -> (script: URL, log: URL) {
        let script = directory.appendingPathComponent("fake-hermes-cancel-\(UUID().uuidString).py")
        let log = directory.appendingPathComponent("cancel-log-\(UUID().uuidString).jsonl")
        FileManager.default.createFile(atPath: log.path, contents: Data())
        let source = #"""
        #!/usr/bin/python3
        import json, sys, time
        log_path = r"__LOG__"
        def log(m):
            with open(log_path, "a") as f:
                f.write(json.dumps(m) + "\n")
        def send(o):
            sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
        prompts = 0
        for line in sys.stdin:
            if not line.strip(): continue
            msg = json.loads(line)
            log(msg)
            method = msg.get("method"); rid = msg.get("id"); params = msg.get("params", {})
            if rid is None: continue
            if method == "initialize":
                send({"jsonrpc":"2.0","id":rid,"result":{"protocolVersion":1}})
            elif method == "session/new":
                send({"jsonrpc":"2.0","id":rid,"result":{"sessionId":"fake-session-1",
                      "models":{"currentModelId":"fake-model"}}})
            elif method == "session/prompt":
                prompts += 1
                if prompts == 1:
                    while True:
                        l = sys.stdin.readline()
                        if not l: sys.exit(0)
                        m = json.loads(l)
                        log(m)
                        if m.get("method") == "session/cancel":
                            time.sleep(0.25)
                            send({"jsonrpc":"2.0","id":rid,"result":{"stopReason":"cancelled"}})
                            break
                else:
                    sid = params.get("sessionId", "")
                    send({"jsonrpc":"2.0","method":"session/update",
                          "params":{"sessionId":sid,"update":{"sessionUpdate":"agent_message_chunk",
                                    "content":{"type":"text","text":"second-ok"},"messageId":"m2"}}})
                    send({"jsonrpc":"2.0","id":rid,"result":{"stopReason":"end_turn"}})
            else:
                send({"jsonrpc":"2.0","id":rid,"result":{}})
        """#
        try source.replacingOccurrences(of: "__LOG__", with: log.path)
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: script.path)
        return (script, log)
    }

    private func waitUntilCondition(timeout: TimeInterval = 3,
                                    _ condition: @escaping () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    private func logContains(_ url: URL, _ needle: String) -> Bool {
        (try? String(contentsOf: url, encoding: .utf8))?.contains(needle) == true
    }

    private func promptCount(_ url: URL) -> Int {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
        return text.split(separator: "\n").filter {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])?["method"] as? String == "session/prompt"
        }.count
    }

    private func waitOnMain(_ condition: @MainActor () -> Bool,
                            timeout: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    func testHermesLocalSessionBeginUsesFakeACPAndStoresSessionID() async throws {
        let script = try makeFakeHermes(in: tempDir)
        let workspace = tempDir.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let config = AppConfig(workspacePath: workspace.path, hermesBinaryPath: script.path)
        let now = Date()
        let session = ChatSession(title: "t", createdAt: now, updatedAt: now, messages: [],
                                  agentKind: .hermes)
        let chat = makeController()
        await chat.begin(session: session, config: config, token: "")
        let running = await waitOnMain { chat.state == .running }
        XCTAssertTrue(running, "Hermes 本地会话应启动成功：\(chat.state)")
        XCTAssertEqual(chat.activeSession?.hermesSessionID, "fake-session-1")
        XCTAssertNil(chat.activeSession?.claudeSessionID)
        XCTAssertEqual(chat.model, "fake-model")
        XCTAssertEqual(chat.agentKind, .hermes)
        XCTAssertEqual(chat.agentDisplayName, "Hermes")
        await chat.shutdown(invalidateStartup: true)
    }

    func testHermesSessionIDDoesNotOverwriteClaudeSessionID() async throws {
        let script = try makeFakeHermes(in: tempDir)
        let workspace = tempDir.appendingPathComponent("ws2", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let config = AppConfig(workspacePath: workspace.path, hermesBinaryPath: script.path)
        let now = Date()
        let session = ChatSession(claudeSessionID: "claude-old", title: "t",
                                  createdAt: now, updatedAt: now, messages: [],
                                  agentKind: .hermes)
        let chat = makeController()
        await chat.begin(session: session, config: config, token: "")
        let running = await waitOnMain { chat.state == .running }
        XCTAssertTrue(running)
        XCTAssertEqual(chat.activeSession?.claudeSessionID, "claude-old")
        XCTAssertEqual(chat.activeSession?.hermesSessionID, "fake-session-1")
        chat.send("hi")
        let sawResult = await waitOnMain {
            chat.messages.contains(where: { message in
                if case .result = message.kind { return true }
                return false
            })
        }
        XCTAssertTrue(sawResult, "Hermes 轮次应产生 result 消息")
        chat.persistNow()
        XCTAssertEqual(chat.activeSession?.claudeSessionID, "claude-old",
                       "persistNow 也不得把 Hermes 会话 id 写入 claudeSessionID")
        XCTAssertEqual(chat.activeSession?.hermesSessionID, "fake-session-1")
        await chat.shutdown(invalidateStartup: true)
    }

    func testHermesLogsUseHermesSource() async throws {
        let script = try makeFakeHermes(in: tempDir)
        let workspace = tempDir.appendingPathComponent("ws-log", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let config = AppConfig(workspacePath: workspace.path, hermesBinaryPath: script.path)
        let now = Date()
        let session = ChatSession(title: "t", createdAt: now, updatedAt: now, messages: [],
                                  agentKind: .hermes)
        let store = LogStore(capacity: 200,
                             fileURL: tempDir.appendingPathComponent("hermes-logs.ndjson"))
        let chat = makeController(logStore: store)
        await chat.begin(session: session, config: config, token: "")
        let running = await waitOnMain { chat.state == .running }
        XCTAssertTrue(running)
        let ready = await waitUntilCondition(timeout: 2) {
            await store.snapshot().contains(where: { $0.text.contains("进程已就绪") })
        }
        XCTAssertTrue(ready)
        let entries = await store.snapshot()
        XCTAssertFalse(entries.contains { $0.source == "claude" || $0.source == "claude stderr" },
                       "Hermes 会话日志来源不得显示为 Claude")
        XCTAssertTrue(entries.contains { $0.source == "hermes" })
        await chat.shutdown(invalidateStartup: true)
    }

    func testHermesInterruptDoesNotUnlockBeforeCancelledResult() async throws {
        let (script, log) = try makeCancelableFakeHermes(in: tempDir)
        let workspace = tempDir.appendingPathComponent("ws-cancel", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let config = AppConfig(workspacePath: workspace.path, hermesBinaryPath: script.path)
        let now = Date()
        let session = ChatSession(title: "t", createdAt: now, updatedAt: now, messages: [],
                                  agentKind: .hermes)
        let chat = makeController()
        await chat.begin(session: session, config: config, token: "")
        let running = await waitOnMain { chat.state == .running }
        XCTAssertTrue(running)
        chat.send("first")
        let firstPrompt = await waitUntilCondition {
            self.logContains(log, "session/prompt")
        }
        XCTAssertTrue(firstPrompt)
        chat.interrupt()
        let cancelSent = await waitUntilCondition {
            self.logContains(log, "session/cancel")
        }
        XCTAssertTrue(cancelSent)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(chat.isTurnActive,
                      "Hermes 在收到 cancelled 结果前不得提前解锁输入")
        let unlocked = await waitOnMain { !chat.isTurnActive }
        XCTAssertTrue(unlocked)
        XCTAssertTrue(chat.messages.contains(where: { message in
            if case .result(let summary, _, _, _) = message.kind { return summary == "已中断" }
            return false
        }))
        chat.send("second")
        let delivered = await waitUntilCondition {
            self.promptCount(log) >= 2
        }
        XCTAssertTrue(delivered, "取消完成后立即发送的下一条消息必须送达 Hermes")
        await chat.shutdown(invalidateStartup: true)
    }

    func testHermesLocalSessionCleansHelperConfig() async throws {
        let script = try makeFakeHermes(in: tempDir)
        let workspace = tempDir.appendingPathComponent("ws3", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let config = AppConfig(workspacePath: workspace.path, hermesBinaryPath: script.path)
        let now = Date()
        let session = ChatSession(title: "t", createdAt: now, updatedAt: now, messages: [],
                                  agentKind: .hermes)
        let sessionDir = AppPaths.mcpDirectory
            .appendingPathComponent(session.id.uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        let staleHelper = sessionDir.appendingPathComponent("helper-config.json")
        try Data("{}".utf8).write(to: staleHelper)

        let chat = makeController()
        await chat.begin(session: session, config: config, token: "")
        let running = await waitOnMain { chat.state == .running }
        XCTAssertTrue(running)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleHelper.path),
                       "本机 Hermes 会话应清理旧 helper 配置")
        let mcpConfig = sessionDir.appendingPathComponent("mcp-config.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: mcpConfig.path),
                       "Hermes 会话不需要 Claude 的 mcp-config.json")
        await chat.shutdown(invalidateStartup: true)
    }
}
