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

    private func makeController() -> ChatController {
        ChatController(
            coordinator: PermissionCoordinator(),
            transcriptStore: TranscriptStore(directory: tempDir.appendingPathComponent("sessions")),
            logStore: LogStore(capacity: 50,
                               fileURL: tempDir.appendingPathComponent("logs.ndjson")),
            secretStore: InMemorySecretStore())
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
