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
        await service.send(text: "/model", focusMachine: "win-pc")
        _ = await waitUntil(timeout: .seconds(5)) { recorder.results.count >= 1 }
        await service.send(text: "hi", focusMachine: nil)
        _ = await waitUntil(timeout: .seconds(5)) { recorder.results.count >= 2 }
        let prompts = promptBlocks(fixture)
        XCTAssertEqual(prompts.count, 2)
        XCTAssertEqual(prompts[0].count, 1)
        XCTAssertEqual(prompts[0][0]["text"] as? String, "/model",
                       "斜杠命令必须原样发送，即使设置了关注机器")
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

    // MARK: - Task 6: 流式提交、工具与权限

    private func permissionResponses(_ fixture: FakeHermesAgent.Fixture) -> [[String: Any]] {
        FakeHermesAgent.logObjects(fixture.log).compactMap {
            $0["permissionResponse"] as? [String: Any]
        }
    }

    private func outcomeOptionID(_ response: [String: Any]) -> String? {
        ((response["result"] as? [String: Any])?["outcome"] as? [String: Any])?["optionId"] as? String
    }

    private func outcomeKind(_ response: [String: Any]) -> String? {
        ((response["result"] as? [String: Any])?["outcome"] as? [String: Any])?["outcome"] as? String
    }

    private func startRunning(_ fixture: FakeHermesAgent.Fixture,
                              service: HermesProcessService,
                              recorder: HermesEventRecorder,
                              options: HermesLaunchOptions = HermesLaunchOptions()) async {
        _ = await service.start(makeSpec(fixture), options: options,
                                onEvent: { recorder.record($0) })
        _ = await waitUntilContains(recorder) {
            if case .stateChanged(.running) = $0 { return true }
            return false
        }
    }

    func testChunksEmitDeltasAndCommitOnToolAndTurnEnd() async throws {
        let fixture = try makeFixture(scenario: [
            "sessionId": "s1", "model": "m1",
            "promptActions": [
                ["text": "Hel", "messageId": "m1"],
                ["text": "lo", "messageId": "m1"],
                ["toolCall": ["toolCallId": "t1", "title": "读出文件", "kind": "read",
                              "status": "pending", "rawInput": ["path": "/a"]]],
                ["toolUpdate": ["toolCallId": "t1", "status": "completed", "rawOutput": "data"]],
                ["text": "Done", "messageId": "m2"],
            ],
        ])
        let service = HermesProcessService(prompting: HermesFakePrompter())
        let recorder = HermesEventRecorder()
        await startRunning(fixture, service: service, recorder: recorder)
        await service.send(text: "hi", focusMachine: nil)
        let done = await waitUntilContains(recorder) {
            if case .item(.event(.result)) = $0 { return true }
            return false
        }
        XCTAssertTrue(done)
        let events = recorder.events2
        let texts = events.compactMap { event -> String? in
            if case .textDelta(let text) = event { return text }
            return nil
        }
        XCTAssertEqual(texts, ["Hel", "lo", "Done"])
        let assistantIndex = events.firstIndex {
            if case .assistantText("Hello") = $0 { return true }
            return false
        }
        let toolIndex = events.firstIndex {
            if case .toolUse(id: "t1", name: _, inputJSON: _) = $0 { return true }
            return false
        }
        let doneIndex = events.firstIndex {
            if case .assistantText("Done") = $0 { return true }
            return false
        }
        XCTAssertNotNil(assistantIndex)
        XCTAssertNotNil(toolIndex)
        XCTAssertNotNil(doneIndex)
        if let assistantIndex, let toolIndex, let doneIndex {
            XCTAssertLessThan(assistantIndex, toolIndex, "工具前的旁白应先提交")
            XCTAssertLessThan(toolIndex, doneIndex)
        }
        await service.stop()
    }

    func testThoughtFlushesWhenTextStarts() async throws {
        let fixture = try makeFixture(scenario: [
            "sessionId": "s1", "model": "m1",
            "promptActions": [
                ["text": "think1", "messageId": "m1", "thought": true],
                ["text": "think2", "messageId": "m1", "thought": true],
                ["text": "ans", "messageId": "m1"],
            ],
        ])
        let service = HermesProcessService(prompting: HermesFakePrompter())
        let recorder = HermesEventRecorder()
        await startRunning(fixture, service: service, recorder: recorder)
        await service.send(text: "hi", focusMachine: nil)
        _ = await waitUntilContains(recorder) {
            if case .item(.event(.result)) = $0 { return true }
            return false
        }
        let events = recorder.events2
        let thinking = events.firstIndex {
            if case .assistantThinking("think1think2") = $0 { return true }
            return false
        }
        let text = events.firstIndex {
            if case .assistantText("ans") = $0 { return true }
            return false
        }
        XCTAssertNotNil(thinking)
        XCTAssertNotNil(text)
        if let thinking, let text {
            XCTAssertLessThan(thinking, text)
        }
        await service.stop()
    }

    func testBlankChunkDoesNotProduceAssistantMessage() async throws {
        let fixture = try makeFixture(scenario: [
            "sessionId": "s1", "model": "m1",
            "promptActions": [["text": "   ", "messageId": "m1"]],
        ])
        let service = HermesProcessService(prompting: HermesFakePrompter())
        let recorder = HermesEventRecorder()
        await startRunning(fixture, service: service, recorder: recorder)
        await service.send(text: "hi", focusMachine: nil)
        _ = await waitUntilContains(recorder) {
            if case .item(.event(.result)) = $0 { return true }
            return false
        }
        XCTAssertTrue(recorder.assistantTexts.isEmpty)
        let thinking = recorder.events2.filter {
            if case .assistantThinking = $0 { return true }
            return false
        }
        XCTAssertTrue(thinking.isEmpty)
        await service.stop()
    }

    func testChunkWithoutMessageIDStillCommitsOnToolAndEnd() async throws {
        let fixture = try makeFixture(scenario: [
            "sessionId": "s1", "model": "m1",
            "promptActions": [
                ["text": "a"],
                ["toolCall": ["toolCallId": "t1", "title": "T", "kind": "other",
                              "status": "pending", "rawInput": [:]]],
                ["toolUpdate": ["toolCallId": "t1", "status": "completed", "rawOutput": "ok"]],
                ["text": "b"],
            ],
        ])
        let service = HermesProcessService(prompting: HermesFakePrompter())
        let recorder = HermesEventRecorder()
        await startRunning(fixture, service: service, recorder: recorder)
        await service.send(text: "hi", focusMachine: nil)
        _ = await waitUntilContains(recorder) {
            if case .item(.event(.result)) = $0 { return true }
            return false
        }
        XCTAssertEqual(recorder.assistantTexts, ["a", "b"])
        await service.stop()
    }

    func testToolCallAndUpdatesMapToSingleResult() async throws {
        let fixture = try makeFixture(scenario: [
            "sessionId": "s1", "model": "m1",
            "promptActions": [
                ["toolCall": ["toolCallId": "t1", "title": "运行命令", "kind": "execute",
                              "status": "pending", "rawInput": ["command": "ls", "a": 1]]],
                ["toolUpdate": ["toolCallId": "t1", "status": "in_progress"]],
                ["toolUpdate": ["toolCallId": "t1", "status": "completed", "rawOutput": "ok"]],
                ["toolUpdate": ["toolCallId": "t1", "status": "completed", "rawOutput": "dup"]],
            ],
        ])
        let service = HermesProcessService(prompting: HermesFakePrompter())
        let recorder = HermesEventRecorder()
        await startRunning(fixture, service: service, recorder: recorder)
        await service.send(text: "hi", focusMachine: nil)
        _ = await waitUntilContains(recorder) {
            if case .item(.event(.result)) = $0 { return true }
            return false
        }
        let events = recorder.events2
        let toolUse = events.first {
            if case .toolUse(id: "t1", name: "运行命令", inputJSON: let input) = $0 {
                return input == "{\"a\":1,\"command\":\"ls\"}"
            }
            return false
        }
        XCTAssertNotNil(toolUse)
        let progress = events.contains {
            if case .toolProgress(id: "t1", name: "运行命令", elapsedSeconds: _) = $0 { return true }
            return false
        }
        XCTAssertTrue(progress)
        let results = events.compactMap { event -> (String, Bool)? in
            if case .toolResult(id: "t1", output: let output, isError: let isError) = event {
                return (output, isError)
            }
            return nil
        }
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.0, "ok")
        XCTAssertEqual(results.first?.1, false)
        await service.stop()
    }

    func testRawOutputObjectSerializedAndContentFallback() async throws {
        let fixture = try makeFixture(scenario: [
            "sessionId": "s1", "model": "m1",
            "promptActions": [
                ["toolCall": ["toolCallId": "t1", "title": "T1", "kind": "other",
                              "status": "pending", "rawInput": [:]]],
                ["toolUpdate": ["toolCallId": "t1", "status": "completed",
                                "rawOutput": ["b": 2, "a": 1]]],
                ["toolCall": ["toolCallId": "t2", "title": "T2", "kind": "other",
                              "status": "pending", "rawInput": [:]]],
                ["toolUpdate": ["toolCallId": "t2", "status": "failed",
                                "content": [
                                    ["type": "content", "content": ["type": "text", "text": "hello"]],
                                    ["type": "content", "content": ["type": "text", "text": "world"]],
                                ]]],
            ],
        ])
        let service = HermesProcessService(prompting: HermesFakePrompter())
        let recorder = HermesEventRecorder()
        await startRunning(fixture, service: service, recorder: recorder)
        await service.send(text: "hi", focusMachine: nil)
        _ = await waitUntilContains(recorder) {
            if case .item(.event(.result)) = $0 { return true }
            return false
        }
        let results: [String: (String, Bool)] = Dictionary(
            uniqueKeysWithValues: recorder.events2.compactMap { event in
                if case .toolResult(id: let id, output: let output, isError: let isError) = event {
                    return (id, (output, isError))
                }
                return nil
            })
        XCTAssertEqual(results["t1"]?.0, "{\"a\":1,\"b\":2}")
        XCTAssertEqual(results["t1"]?.1, false)
        XCTAssertEqual(results["t2"]?.0, "hello\nworld")
        XCTAssertEqual(results["t2"]?.1, true)
        await service.stop()
    }

    func testOtherUpdatesSurfaceOnlyAsRawSystemEvents() async throws {
        let fixture = try makeFixture(scenario: [
            "sessionId": "s1", "model": "m1",
            "promptActions": [
                ["update": ["sessionUpdate": "plan", "entries": []]],
                ["update": ["sessionUpdate": "usage_update", "used": 1, "size": 10]],
                ["update": ["sessionUpdate": "session_info_update", "title": "x"]],
            ],
        ])
        let service = HermesProcessService(prompting: HermesFakePrompter())
        let recorder = HermesEventRecorder()
        await startRunning(fixture, service: service, recorder: recorder)
        await service.send(text: "hi", focusMachine: nil)
        _ = await waitUntilContains(recorder) {
            if case .item(.event(.result)) = $0 { return true }
            return false
        }
        let subtypes = recorder.events2.compactMap { event -> String? in
            if case .system(let subtype, _) = event { return subtype }
            return nil
        }
        XCTAssertEqual(subtypes, ["acp_plan", "acp_usage_update", "acp_session_info_update"])
        XCTAssertTrue(recorder.assistantTexts.isEmpty)
        await service.stop()
    }

    func testPromptStopReasonsMapToResults() async throws {
        let fixture = try makeFixture(scenario: [
            "sessionId": "s1", "model": "m1",
            "promptScripts": [
                ["actions": [], "stopReason": "end_turn"],
                ["actions": [], "stopReason": "cancelled"],
                ["actions": [], "stopReason": "refusal"],
            ],
        ])
        let service = HermesProcessService(prompting: HermesFakePrompter())
        let recorder = HermesEventRecorder()
        await startRunning(fixture, service: service, recorder: recorder)
        for index in 1...3 {
            await service.send(text: "m\(index)", focusMachine: nil)
            let ok = await waitUntil(timeout: .seconds(5)) { recorder.results.count >= index }
            XCTAssertTrue(ok)
        }
        XCTAssertEqual(recorder.results.map(\.summary), ["完成", "已中断", "拒绝回答"])
        XCTAssertEqual(recorder.results.map(\.isError), [false, false, false])
        await service.stop()
    }

    func testPromptRPCErrorEmitsErrorResult() async throws {
        let fixture = try makeFixture(scenario: [
            "sessionId": "s1", "model": "m1",
            "promptScripts": [[
                "actions": [],
                "error": ["code": -32000, "message": "boom"],
            ]],
        ])
        let service = HermesProcessService(prompting: HermesFakePrompter())
        let recorder = HermesEventRecorder()
        await startRunning(fixture, service: service, recorder: recorder)
        await service.send(text: "hi", focusMachine: nil)
        _ = await waitUntil(timeout: .seconds(5)) { recorder.results.count >= 1 }
        XCTAssertEqual(recorder.results.first?.isError, true)
        XCTAssertEqual(recorder.results.first?.summary, "Hermes 错误：boom")
        await service.stop()
    }

    private func permissionScenario(options: [[String: Any]]) -> [String: Any] {
        [
            "sessionId": "s1", "model": "m1",
            "promptActions": [[
                "permission": [
                    "id": 9100,
                    "toolCall": ["toolCallId": "perm-check-1", "title": "Pick",
                                 "kind": "other", "status": "pending",
                                 "rawInput": ["question": "Q"]],
                    "options": options,
                ],
            ]],
        ]
    }

    func testClarifyCardSelectsSkipEvenInManualMode() async throws {
        let options: [[String: Any]] = [
            ["optionId": "choice-0", "kind": "allow_once", "name": "A"],
            ["optionId": "choice-1", "kind": "allow_once", "name": "B"],
            ["optionId": "skip", "kind": "reject_once", "name": "Skip"],
        ]
        for autoApprove in [true, false] {
            let fixture = try makeFixture(scenario: permissionScenario(options: options))
            let prompter = HermesFakePrompter(decisions: [
                PermissionDecision(choice: .allowOnce),
            ])
            let service = HermesProcessService(prompting: prompter)
            let recorder = HermesEventRecorder()
            await startRunning(fixture, service: service, recorder: recorder,
                               options: HermesLaunchOptions(autoApprovePermissions: autoApprove))
            await service.send(text: "hi", focusMachine: nil)
            _ = await waitUntil(timeout: .seconds(5)) { recorder.results.count >= 1 }
            let responses = permissionResponses(fixture)
            XCTAssertEqual(responses.count, 1, "autoApprove=\(autoApprove)")
            XCTAssertEqual(outcomeOptionID(responses.first ?? [:]), "skip",
                           "澄清卡片必须回 skip（autoApprove=\(autoApprove)）")
            let asked = await prompter.asked
            XCTAssertTrue(asked.isEmpty, "澄清卡片不应询问用户")
            await service.stop()
        }
    }

    func testAllowOnceWithoutAllowOnceOptionFailsClosed() async throws {
        let options: [[String: Any]] = [
            ["optionId": "allow_always", "kind": "allow_always", "name": "Allow always"],
            ["optionId": "deny", "kind": "reject_once", "name": "Deny"],
        ]
        let fixture = try makeFixture(scenario: permissionScenario(options: options))
        let prompter = HermesFakePrompter(decisions: [
            PermissionDecision(choice: .allowOnce),
        ])
        let service = HermesProcessService(prompting: prompter)
        let recorder = HermesEventRecorder()
        await startRunning(fixture, service: service, recorder: recorder,
                           options: HermesLaunchOptions(autoApprovePermissions: false))
        await service.send(text: "hi", focusMachine: nil)
        _ = await waitUntil(timeout: .seconds(5)) { recorder.results.count >= 1 }
        let responses = permissionResponses(fixture)
        XCTAssertEqual(responses.count, 1)
        let result = responses.first?["result"] as? [String: Any]
        let outcome = result?["outcome"] as? [String: Any]
        XCTAssertEqual(outcome?["outcome"] as? String, "cancelled",
                       "缺少 allow_once 时「允许一次」必须 fail closed，不得回 allow_always")
        let asked = await prompter.asked
        XCTAssertEqual(asked.count, 1)
        await service.stop()
    }

    func testAutoApproveSelectsAllowSessionPriority() async throws {
        let fixture = try makeFixture(scenario: permissionScenario(options: [
            ["optionId": "allow_once", "kind": "allow_once", "name": "Allow once"],
            ["optionId": "allow_session", "kind": "allow_always", "name": "Allow for session"],
            ["optionId": "deny", "kind": "reject_once", "name": "Deny"],
        ]))
        let prompter = HermesFakePrompter()
        let service = HermesProcessService(prompting: prompter)
        let recorder = HermesEventRecorder()
        await startRunning(fixture, service: service, recorder: recorder,
                           options: HermesLaunchOptions(autoApprovePermissions: true))
        await service.send(text: "hi", focusMachine: nil)
        _ = await waitUntil(timeout: .seconds(5)) { recorder.results.count >= 1 }
        let responses = permissionResponses(fixture)
        XCTAssertEqual(responses.count, 1)
        XCTAssertEqual(outcomeOptionID(responses.first ?? [:]), "allow_session")
        let asked = await prompter.asked
        XCTAssertTrue(asked.isEmpty)
        await service.stop()
    }

    func testManualApprovalMapsChoicesToOptionIDs() async throws {
        let options: [[String: Any]] = [
            ["optionId": "allow_once", "kind": "allow_once", "name": "Allow once"],
            ["optionId": "allow_session", "kind": "allow_always", "name": "Allow for session"],
            ["optionId": "deny", "kind": "reject_once", "name": "Deny"],
        ]
        let fixture = try makeFixture(scenario: [
            "sessionId": "s1", "model": "m1",
            "promptScripts": [
                ["actions": [["permission": ["id": 9100, "toolCall": ["toolCallId": "perm-check-1",
                                      "title": "Pick", "kind": "other", "status": "pending",
                                      "rawInput": ["question": "Q"]], "options": options]]]],
                ["actions": [["permission": ["id": 9101, "toolCall": ["toolCallId": "perm-check-2",
                                      "title": "Pick", "kind": "other", "status": "pending",
                                      "rawInput": ["question": "Q"]], "options": options]]]],
                ["actions": [["permission": ["id": 9102, "toolCall": ["toolCallId": "perm-check-3",
                                      "title": "Pick", "kind": "other", "status": "pending",
                                      "rawInput": ["question": "Q"]], "options": options]]]],
            ],
        ])
        let prompter = HermesFakePrompter(decisions: [
            PermissionDecision(choice: .allowOnce),
            PermissionDecision(choice: .allowSession),
            PermissionDecision(choice: .deny, message: "用户拒绝"),
        ])
        let service = HermesProcessService(prompting: prompter)
        let recorder = HermesEventRecorder()
        await startRunning(fixture, service: service, recorder: recorder,
                           options: HermesLaunchOptions(autoApprovePermissions: false))
        for index in 1...3 {
            await service.send(text: "m\(index)", focusMachine: nil)
            let ok = await waitUntil(timeout: .seconds(5)) { recorder.results.count >= index }
            XCTAssertTrue(ok)
        }
        let responses = permissionResponses(fixture)
        XCTAssertEqual(responses.count, 3)
        XCTAssertEqual(outcomeOptionID(responses[0]), "allow_once")
        XCTAssertEqual(outcomeOptionID(responses[1]), "allow_session")
        XCTAssertEqual(outcomeOptionID(responses[2]), "deny")
        let asked = await prompter.asked
        XCTAssertEqual(asked.count, 3)
        XCTAssertEqual(asked[0].id, "acp-9100")
        XCTAssertEqual(asked[0].toolName, "Pick")
        XCTAssertEqual(asked[0].toolUseID, "perm-check-1")
        XCTAssertEqual(asked[0].inputJSON, "{\"question\":\"Q\"}")
        await service.stop()
    }

    func testManualApprovalWithoutMatchingOptionReturnsCancelled() async throws {
        let fixture = try makeFixture(scenario: permissionScenario(options: [
            ["optionId": "other", "kind": "info", "name": "x"],
        ]))
        let prompter = HermesFakePrompter(decisions: [PermissionDecision(choice: .allowOnce)])
        let service = HermesProcessService(prompting: prompter)
        let recorder = HermesEventRecorder()
        await startRunning(fixture, service: service, recorder: recorder,
                           options: HermesLaunchOptions(autoApprovePermissions: false))
        await service.send(text: "hi", focusMachine: nil)
        _ = await waitUntil(timeout: .seconds(5)) { recorder.results.count >= 1 }
        let responses = permissionResponses(fixture)
        XCTAssertEqual(responses.count, 1)
        XCTAssertEqual(outcomeKind(responses.first ?? [:]), "cancelled")
        await service.stop()
    }

    func testStopCancelsPendingPermissionPrompt() async throws {
        let fixture = try makeFixture(scenario: permissionScenario(options: [
            ["optionId": "allow_once", "kind": "allow_once", "name": "Allow once"],
            ["optionId": "deny", "kind": "reject_once", "name": "Deny"],
        ]))
        let prompter = HermesFakePrompter(blocksUntilCancelled: true)
        let service = HermesProcessService(prompting: prompter)
        let recorder = HermesEventRecorder()
        await startRunning(fixture, service: service, recorder: recorder,
                           options: HermesLaunchOptions(autoApprovePermissions: false))
        await service.send(text: "hi", focusMachine: nil)
        let asked = await waitUntil(timeout: .seconds(5)) { await prompter.asked.count >= 1 }
        XCTAssertTrue(asked)
        await service.stop()
        let cancelled = await prompter.cancelled
        XCTAssertTrue(cancelled.contains("acp-9100"))
        let finalState = await service.state
        if case .stopped = finalState {} else { XCTFail("expected stopped, got \(finalState)") }
    }

}
