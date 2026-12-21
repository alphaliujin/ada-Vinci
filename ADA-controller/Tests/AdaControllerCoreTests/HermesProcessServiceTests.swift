// HermesProcessServiceTests.swift
// HermesProcessService 的握手、恢复、发送、中断、停止与事件映射契约测试。

import Foundation
import XCTest
@testable import AdaControllerCore

/// 线程安全事件记录器。
private final class HermesEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [ClaudeProcessEvent] = []

    func record(_ event: ClaudeProcessEvent) {
        lock.lock(); storage.append(event); lock.unlock()
    }

    var events: [ClaudeProcessEvent] {
        lock.lock(); defer { lock.unlock() }; return storage
    }

    var stateChanges: [ClaudeProcessState] {
        events.compactMap {
            if case .stateChanged(let state) = $0 { return state }
            return nil
        }
    }

    var items: [ClaudeStreamItem] {
        events.compactMap {
            if case .item(let item) = $0 { return item }
            return nil
        }
    }

    var events2: [ClaudeEvent] {
        items.compactMap {
            if case .event(let event) = $0 { return event }
            return nil
        }
    }

    var sessionIDs: [String] {
        events.compactMap {
            if case .sessionID(let id) = $0 { return id }
            return nil
        }
    }

    var models: [String?] {
        events.compactMap {
            if case .modelChanged(let model) = $0 { return model }
            return nil
        }
    }

    var results: [(isError: Bool, summary: String)] {
        events2.compactMap {
            if case .result(let isError, let summary, _, _, _) = $0 { return (isError, summary) }
            return nil
        }
    }

    var assistantTexts: [String] {
        events2.compactMap {
            if case .assistantText(let text) = $0 { return text }
            return nil
        }
    }
}

/// 可编程权限询问桩。
private actor HermesFakePrompter: PermissionPrompting {
    private var decisions: [PermissionDecision]
    private let blocksUntilCancelled: Bool
    private var pending: [String: CheckedContinuation<PermissionDecision, Never>] = [:]
    private(set) var asked: [PermissionRequest] = []
    private(set) var cancelled: [String] = []

    init(decisions: [PermissionDecision] = [], blocksUntilCancelled: Bool = false) {
        self.decisions = decisions
        self.blocksUntilCancelled = blocksUntilCancelled
    }

    func ask(_ request: PermissionRequest) async -> PermissionDecision {
        asked.append(request)
        if blocksUntilCancelled {
            return await withCheckedContinuation { continuation in
                pending[request.id] = continuation
            }
        }
        guard !decisions.isEmpty else {
            return PermissionDecision(choice: .deny, message: "用户拒绝")
        }
        return decisions.removeFirst()
    }

    func cancel(_ requestID: String) async {
        cancelled.append(requestID)
        pending.removeValue(forKey: requestID)?.resume(
            returning: PermissionDecision(choice: .deny, message: "权限请求已撤回"))
    }
}

final class HermesProcessServiceTests: XCTestCase {

    private let testEnvironment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = try makeTempDir()
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: tempDir.path)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try super.tearDownWithError()
    }

    // MARK: - 辅助

    private func makeFixture(scenario: [String: Any]) throws -> FakeHermesAgent.Fixture {
        try FakeHermesAgent.makeScript(in: tempDir, scenario: scenario)
    }

    private func makeSpec(_ fixture: FakeHermesAgent.Fixture) -> LaunchSpec {
        LaunchSpec(executable: fixture.script,
                   arguments: [fixture.scenario.path, fixture.log.path],
                   environment: testEnvironment,
                   currentDirectory: tempDir)
    }

    private func makeOptions(resume: String? = nil,
                             mcp: [HermesMCPServer] = [],
                             context: String = "CTX",
                             autoApprove: Bool = true,
                             handshakeTimeout: TimeInterval = 5) -> HermesLaunchOptions {
        HermesLaunchOptions(resumeSessionID: resume,
                            mcpServers: mcp,
                            contextPrompt: context,
                            autoApprovePermissions: autoApprove,
                            handshakeTimeout: handshakeTimeout)
    }

    private func waitUntilContains(_ recorder: HermesEventRecorder,
                                   timeout: Duration = .seconds(5),
                                   _ predicate: @escaping @Sendable (ClaudeProcessEvent) -> Bool) async -> Bool {
        await waitUntil(timeout: timeout) { recorder.events.contains(where: predicate) }
    }

    private func methods(_ fixture: FakeHermesAgent.Fixture) -> [String] {
        FakeHermesAgent.logObjects(fixture.log).compactMap { $0["method"] as? String }
    }

    private func request(_ fixture: FakeHermesAgent.Fixture, method: String) -> [[String: Any]] {
        FakeHermesAgent.logObjects(fixture.log).filter { ($0["method"] as? String) == method }
    }

    private func promptBlocks(_ fixture: FakeHermesAgent.Fixture) -> [[[String: Any]]] {
        request(fixture, method: "session/prompt").map {
            (($0["params"] as? [String: Any])?["prompt"] as? [[String: Any]]) ?? []
        }
    }

    // MARK: - 握手

    func testHandshakeNewSessionEmitsSessionModelAndRunning() async throws {
        let fixture = try makeFixture(scenario: [
            "sessionId": "fake-session-1", "model": "fake-model",
        ])
        let service = HermesProcessService(prompting: HermesFakePrompter())
        let recorder = HermesEventRecorder()
        let mcp = [HermesMCPServer(name: "ada", command: "/bin/echo",
                                   args: ["--config", "/tmp/cfg"])]
        let token = await service.start(makeSpec(fixture),
                                        options: makeOptions(mcp: mcp),
                                        onEvent: { recorder.record($0) })
        XCTAssertNotNil(token)
        let ok = await waitUntilContains(recorder) {
            if case .stateChanged(.running) = $0 { return true }
            return false
        }
        XCTAssertTrue(ok)
        XCTAssertEqual(recorder.sessionIDs, ["fake-session-1"])
        XCTAssertEqual(recorder.models, ["fake-model"])

        let logs = FakeHermesAgent.logObjects(fixture.log)
        let initMsg = try XCTUnwrap(logs.first { ($0["method"] as? String) == "initialize" })
        let initParams = try XCTUnwrap(initMsg["params"] as? [String: Any])
        XCTAssertEqual(initParams["protocolVersion"] as? Int, 1)
        XCTAssertEqual((initParams["clientInfo"] as? [String: Any])?["name"] as? String,
                       "ADA-controller")
        let newMsg = try XCTUnwrap(logs.first { ($0["method"] as? String) == "session/new" })
        let newParams = try XCTUnwrap(newMsg["params"] as? [String: Any])
        XCTAssertEqual(newParams["cwd"] as? String, tempDir.path)
        let servers = try XCTUnwrap(newParams["mcpServers"] as? [[String: Any]])
        XCTAssertEqual(servers.count, 1)
        XCTAssertEqual(servers[0]["name"] as? String, "ada")
        XCTAssertEqual(servers[0]["command"] as? String, "/bin/echo")
        XCTAssertEqual(servers[0]["args"] as? [String], ["--config", "/tmp/cfg"])
        XCTAssertEqual((servers[0]["env"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual(recorder.stateChanges.prefix(2), [.starting, .running])
        await service.stop()
    }

    func testHandshakeLocalSessionPassesEmptyMCPServers() async throws {
        let fixture = try makeFixture(scenario: ["sessionId": "s1", "model": "m1"])
        let service = HermesProcessService(prompting: HermesFakePrompter())
        let recorder = HermesEventRecorder()
        _ = await service.start(makeSpec(fixture),
                                options: makeOptions(mcp: []),
                                onEvent: { recorder.record($0) })
        let newMsg = try XCTUnwrap(request(fixture, method: "session/new").first)
        let params = try XCTUnwrap(newMsg["params"] as? [String: Any])
        XCTAssertEqual((params["mcpServers"] as? [[String: Any]])?.count, 0)
        await service.stop()
    }

    func testResumeDropsReplayedUpdatesBeforeResponse() async throws {
        let fixture = try makeFixture(scenario: [
            "sessionId": "held-1", "model": "m1", "resumeReplay": true,
        ])
        let service = HermesProcessService(prompting: HermesFakePrompter())
        let recorder = HermesEventRecorder()
        let token = await service.start(makeSpec(fixture),
                                        options: makeOptions(resume: "held-1"),
                                        onEvent: { recorder.record($0) })
        XCTAssertNotNil(token)
        let ok = await waitUntilContains(recorder) {
            if case .stateChanged(.running) = $0 { return true }
            return false
        }
        XCTAssertTrue(ok)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(recorder.items.isEmpty, "恢复回放的 session/update 必须全部丢弃")
        XCTAssertTrue(recorder.sessionIDs.isEmpty, "恢复沿用已存 id，不应重发 sessionID")
        let resume = try XCTUnwrap(request(fixture, method: "session/resume").first)
        XCTAssertEqual((resume["params"] as? [String: Any])?["sessionId"] as? String, "held-1")
        await service.stop()
    }

    func testResumeErrorFallsBackToNewSession() async throws {
        let fixture = try makeFixture(scenario: [
            "sessionId": "new-1", "model": "m1", "resumeError": true,
        ])
        let service = HermesProcessService(prompting: HermesFakePrompter())
        let recorder = HermesEventRecorder()
        let token = await service.start(makeSpec(fixture),
                                        options: makeOptions(resume: "old-1"),
                                        onEvent: { recorder.record($0) })
        XCTAssertNotNil(token)
        let ok = await waitUntilContains(recorder) {
            if case .stateChanged(.running) = $0 { return true }
            return false
        }
        XCTAssertTrue(ok)
        XCTAssertEqual(recorder.sessionIDs, ["new-1"])
        XCTAssertEqual(methods(fixture).filter { $0.hasPrefix("session/") },
                       ["session/resume", "session/new"])
        await service.stop()
    }

    func testResumeRefusalFallsBackAndRetriesPromptOnce() async throws {
        let fixture = try makeFixture(scenario: [
            "sessionId": "old-1", "newSessionId": "new-2", "model": "m1",
            "promptScripts": [
                ["actions": [], "stopReason": "refusal"],
                ["actions": [["text": "OK", "messageId": "m1"]], "stopReason": "end_turn"],
            ],
        ])
        let service = HermesProcessService(prompting: HermesFakePrompter())
        let recorder = HermesEventRecorder()
        _ = await service.start(makeSpec(fixture),
                                options: makeOptions(resume: "old-1"),
                                onEvent: { recorder.record($0) })
        await waitUntilContains(recorder) {
            if case .stateChanged(.running) = $0 { return true }
            return false
        }
        await service.send(text: "hello", focusMachine: nil)
        let done = await waitUntilContains(recorder) {
            if case .item(.event(.result)) = $0 { return true }
            return false
        }
        XCTAssertTrue(done)
        XCTAssertEqual(recorder.sessionIDs, ["new-2"])
        XCTAssertEqual(recorder.results.count, 1)
        XCTAssertEqual(recorder.results.first?.isError, false)
        XCTAssertEqual(recorder.results.first?.summary, "完成")
        let seq = methods(fixture).filter { $0.hasPrefix("session/") }
        XCTAssertEqual(seq, ["session/resume", "session/prompt", "session/new", "session/prompt"])
        let prompts = promptBlocks(fixture)
        XCTAssertEqual(prompts.count, 2)
        XCTAssertEqual(prompts[1].first?["text"] as? String, "CTX",
                       "新会话重试的 prompt 必须附带上下文块")
        await service.stop()
    }

    // MARK: - 发送

    func testSendPromptContextOnlyOnFirstTurnAndFocusPrefix() async throws {
        let fixture = try makeFixture(scenario: ["sessionId": "s1", "model": "m1"])
        let service = HermesProcessService(prompting: HermesFakePrompter())
        let recorder = HermesEventRecorder()
        _ = await service.start(makeSpec(fixture), options: makeOptions(),
                                onEvent: { recorder.record($0) })
        await waitUntilContains(recorder) {
            if case .stateChanged(.running) = $0 { return true }
            return false
        }
        await service.send(text: "hello", focusMachine: " win-pc ")
        let firstDone = await waitUntil(timeout: .seconds(5)) { recorder.results.count >= 1 }
        XCTAssertTrue(firstDone)
        await service.send(text: "again", focusMachine: nil)
        let secondDone = await waitUntil(timeout: .seconds(5)) { recorder.results.count >= 2 }
        XCTAssertTrue(secondDone)
        let prompts = promptBlocks(fixture)
        XCTAssertEqual(prompts.count, 2)
        XCTAssertEqual(prompts[0].count, 2)
        XCTAssertEqual(prompts[0][0]["text"] as? String, "CTX")
        XCTAssertEqual(prompts[0][1]["text"] as? String,
                       "[控制端上下文] 当前关注机器：win-pc\n\nhello")
        XCTAssertEqual(prompts[1].count, 1)
        XCTAssertEqual(prompts[1][0]["text"] as? String, "again")
        await service.stop()
    }

    func testSlashTextDoesNotConsumeContextPrompt() async throws {
        let fixture = try makeFixture(scenario: ["sessionId": "s1", "model": "m1"])
        let service = HermesProcessService(prompting: HermesFakePrompter())
        let recorder = HermesEventRecorder()
        _ = await service.start(makeSpec(fixture), options: makeOptions(),
                                onEvent: { recorder.record($0) })
        await waitUntilContains(recorder) {
            if case .stateChanged(.running) = $0 { return true }
            return false
        }
        await service.send(text: "/model", focusMachine: nil)
        _ = await waitUntil(timeout: .seconds(5)) { recorder.results.count >= 1 }
        await service.send(text: "hi", focusMachine: nil)
        _ = await waitUntil(timeout: .seconds(5)) { recorder.results.count >= 2 }
        let prompts = promptBlocks(fixture)
        XCTAssertEqual(prompts.count, 2)
        XCTAssertEqual(prompts[0].count, 1)
        XCTAssertEqual(prompts[0][0]["text"] as? String, "/model")
        XCTAssertEqual(prompts[1].count, 2)
        XCTAssertEqual(prompts[1][0]["text"] as? String, "CTX")
        await service.stop()
    }

    // MARK: - 控制与停止

    func testInterruptSendsCancelNotification() async throws {
        let fixture = try makeFixture(scenario: ["sessionId": "s1", "model": "m1"])
        let service = HermesProcessService(prompting: HermesFakePrompter())
        let recorder = HermesEventRecorder()
        _ = await service.start(makeSpec(fixture), options: makeOptions(),
                                onEvent: { recorder.record($0) })
        await waitUntilContains(recorder) {
            if case .stateChanged(.running) = $0 { return true }
            return false
        }
        let confirmed = await service.interrupt()
        XCTAssertTrue(confirmed)
        var sawCancel = false
        for _ in 0..<100 {
            if self.methods(fixture).contains("session/cancel") {
                sawCancel = true
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(sawCancel)
        let cancel = try XCTUnwrap(request(fixture, method: "session/cancel").first)
        XCTAssertEqual((cancel["params"] as? [String: Any])?["sessionId"] as? String, "s1")
        await service.stop()
    }

    func testSetModelAndPermissionModeSendRPCs() async throws {
        let fixture = try makeFixture(scenario: ["sessionId": "s1", "model": "m1"])
        let service = HermesProcessService(prompting: HermesFakePrompter())
        let recorder = HermesEventRecorder()
        _ = await service.start(makeSpec(fixture), options: makeOptions(),
                                onEvent: { recorder.record($0) })
        await waitUntilContains(recorder) {
            if case .stateChanged(.running) = $0 { return true }
            return false
        }
        let modelOK = await service.setModel("new-model")
        XCTAssertTrue(modelOK)
        let modeOK = await service.setPermissionMode(.acceptEdits)
        XCTAssertTrue(modeOK)
        let setModel = try XCTUnwrap(request(fixture, method: "session/set_model").first)
        let modelParams = try XCTUnwrap(setModel["params"] as? [String: Any])
        XCTAssertEqual(modelParams["sessionId"] as? String, "s1")
        XCTAssertEqual(modelParams["modelId"] as? String, "new-model")
        let setMode = try XCTUnwrap(request(fixture, method: "session/set_mode").first)
        let modeParams = try XCTUnwrap(setMode["params"] as? [String: Any])
        XCTAssertEqual(modeParams["modeId"] as? String, "accept_edits")
        XCTAssertEqual(recorder.models.last ?? nil, "new-model")
        await service.stop()
    }

    func testStopIsBoundedAndEmitsStoppedOnce() async throws {
        let fixture = try makeFixture(scenario: ["sessionId": "s1", "model": "m1"])
        let service = HermesProcessService(prompting: HermesFakePrompter())
        let recorder = HermesEventRecorder()
        _ = await service.start(makeSpec(fixture), options: makeOptions(),
                                onEvent: { recorder.record($0) })
        await waitUntilContains(recorder) {
            if case .stateChanged(.running) = $0 { return true }
            return false
        }
        await service.stop()
        await service.stop()
        let stoppedEvents = recorder.events.filter {
            if case .stateChanged(.stopped) = $0 { return true }
            return false
        }
        XCTAssertEqual(stoppedEvents.count, 1)
        let finalState = await service.state
        if case .stopped = finalState {} else { XCTFail("expected stopped, got \(finalState)") }
    }

    func testHandshakeTimeoutFailsCleanly() async throws {
        let fixture = try makeFixture(scenario: ["initializeHang": true])
        let service = HermesProcessService(prompting: HermesFakePrompter())
        let recorder = HermesEventRecorder()
        let token = await service.start(makeSpec(fixture),
                                        options: makeOptions(handshakeTimeout: 0.2),
                                        onEvent: { recorder.record($0) })
        XCTAssertNil(token)
        let failed = recorder.stateChanges.contains {
            if case .failed = $0 { return true }
            return false
        }
        XCTAssertTrue(failed, "握手超时应发出 failed：\(recorder.stateChanges)")
    }

    func testProcessExitDuringTurnEmitsErrorResultThenStopped() async throws {
        let fixture = try makeFixture(scenario: [
            "sessionId": "s1", "model": "m1",
            "promptScripts": [[
                "actions": [["text": "partial", "messageId": "m1"], ["exit": 7]],
            ]],
        ])
        let service = HermesProcessService(prompting: HermesFakePrompter())
        let recorder = HermesEventRecorder()
        _ = await service.start(makeSpec(fixture), options: makeOptions(),
                                onEvent: { recorder.record($0) })
        await waitUntilContains(recorder) {
            if case .stateChanged(.running) = $0 { return true }
            return false
        }
        await service.send(text: "hi", focusMachine: nil)
        let sawStopped = await waitUntilContains(recorder) {
            if case .stateChanged(.stopped) = $0 { return true }
            return false
        }
        XCTAssertTrue(sawStopped)
        XCTAssertEqual(recorder.results.count, 1)
        XCTAssertEqual(recorder.results.first?.isError, true)
        XCTAssertTrue(recorder.results.first?.summary.contains("退出码 7") == true)
        XCTAssertEqual(recorder.assistantTexts, ["partial"])
    }

    func testOversizedStdoutLineFailsSession() async throws {
        let fixture = try makeFixture(scenario: ["oversizedOnInitialize": 4096])
        let service = HermesProcessService(prompting: HermesFakePrompter(), maxLineBytes: 512)
        let recorder = HermesEventRecorder()
        let token = await service.start(makeSpec(fixture), options: makeOptions(),
                                        onEvent: { recorder.record($0) })
        XCTAssertNil(token)
        let failed = recorder.stateChanges.contains {
            if case .failed = $0 { return true }
            return false
        }
        XCTAssertTrue(failed, "超长行应以 failed 收尾：\(recorder.stateChanges)")
    }
}
