// HermesProcessService.swift
// 一个活跃 Hermes 会话的 hermes-acp 子进程服务：握手、ACP 事件映射、权限询问与停止。
//
// 生命周期接口与 ClaudeProcessService 同形，事件仍为 ClaudeProcessEvent，
// 让 ChatController / ChatEventReducer / 会话日志复用现有管线。

import Darwin
import Foundation

/// 传给 Hermes ACP session/new 与 session/resume 的 stdio MCP server 声明。
public struct HermesMCPServer: Equatable, Sendable {
    public var name: String
    public var command: String
    public var args: [String]
    public var env: [String: String]

    public init(name: String, command: String, args: [String], env: [String: String] = [:]) {
        self.name = name
        self.command = command
        self.args = args
        self.env = env
    }
}

/// 启动 Hermes ACP 会话所需的选项。
public struct HermesLaunchOptions: Equatable, Sendable {
    public var resumeSessionID: String?
    public var mcpServers: [HermesMCPServer]
    public var contextPrompt: String
    public var autoApprovePermissions: Bool
    public var handshakeTimeout: TimeInterval

    public init(resumeSessionID: String? = nil,
                mcpServers: [HermesMCPServer] = [],
                contextPrompt: String = "",
                autoApprovePermissions: Bool = true,
                handshakeTimeout: TimeInterval = 60) {
        self.resumeSessionID = resumeSessionID
        self.mcpServers = mcpServers
        self.contextPrompt = contextPrompt
        self.autoApprovePermissions = autoApprovePermissions
        self.handshakeTimeout = handshakeTimeout
    }
}

/// Hermes ACP 进程服务（actor）。
public actor HermesProcessService {

    // MARK: - 依赖与配置

    private let prompting: any PermissionPrompting
    private let requestTimeout: TimeInterval
    private let maxLineBytes: Int

    // MARK: - 传输资源

    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var stdinWriter: HermesStdinWriter?
    private var client: HermesACPClient?
    private var eventSink: (@Sendable (ClaudeProcessEvent) -> Void)?
    private var stdoutContinuation: AsyncStream<Data>.Continuation?
    private var stderrContinuation: AsyncStream<Data>.Continuation?
    private var pumpTasks: [Task<Void, Never>] = []
    private var expectedPumpCount = 0
    private var finishedPumpCount = 0

    // MARK: - 会话状态

    private var currentState: ClaudeProcessState = .idle
    private var sessionGeneration = 0
    private var stoppedEmitted = false
    private var stopRequested = false
    private var options: HermesLaunchOptions?
    private var workspacePath = ""
    private var sessionID: String?
    private var contextSent = false
    private var resumedNeedsFallback = false
    private var retriedPromptAfterResume = false

    // MARK: - 轮次与流式累积

    private var turnActive = false
    private var turnStart: ContinuousClock.Instant?
    private var turnSawNotification = false
    private var turnContextIncluded = false
    private var currentPromptTask: Task<Void, Never>?
    private var currentText = ""
    private var currentThinking = ""
    private var currentMessageID: String?
    private var toolNames: [String: String] = [:]
    private var toolStartTimes: [String: ContinuousClock.Instant] = [:]
    private var completedToolIDs: Set<String> = []
    private var suppressUpdates = false
    private var pendingPermissionRPCIDs: Set<Int> = []

    public init(prompting: any PermissionPrompting,
                requestTimeout: TimeInterval = 5,
                maxLineBytes: Int = NDJSONLimits.maxLineBytes) {
        self.prompting = prompting
        self.requestTimeout = requestTimeout
        self.maxLineBytes = maxLineBytes
    }

    public var state: ClaudeProcessState { currentState }

    // MARK: - 启动与握手

    @discardableResult
    public func start(_ spec: LaunchSpec,
                      options: HermesLaunchOptions,
                      onEvent: @escaping @Sendable (ClaudeProcessEvent) -> Void) async -> Int? {
        if currentState == .starting || currentState == .running {
            onEvent(.stateChanged(.failed("进程已在运行")))
            return nil
        }
        sessionGeneration += 1
        let generation = sessionGeneration
        stopRequested = false
        eventSink = onEvent
        stoppedEmitted = false
        self.options = options
        workspacePath = spec.currentDirectory.path
        sessionID = nil
        contextSent = false
        resumedNeedsFallback = false
        retriedPromptAfterResume = false
        turnActive = false
        turnStart = nil
        turnSawNotification = false
        turnContextIncluded = false
        suppressUpdates = false
        resetStreamState()
        currentState = .starting
        onEvent(.stateChanged(.starting))

        await cancelPendingPermissions()
        await teardownTransport(generation: generation)
        if stopRequested {
            await finishStopped(exitCode: nil, generation: generation)
            return nil
        }

        let process = Process()
        process.executableURL = spec.executable
        process.arguments = spec.arguments
        process.environment = spec.environment
        process.currentDirectoryURL = spec.currentDirectory

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let writer = HermesStdinWriter(handle: stdinPipe.fileHandleForWriting)
        let client = HermesACPClient(write: { data in await writer.write(data) },
                                     defaultTimeout: requestTimeout)

        self.process = process
        self.stdinPipe = stdinPipe
        self.stdoutPipe = stdoutPipe
        self.stderrPipe = stderrPipe
        self.stdinWriter = writer
        self.client = client

        let (stdoutStream, stdoutContinuation) = AsyncStream<Data>.makeStream()
        let (stderrStream, stderrContinuation) = AsyncStream<Data>.makeStream()
        self.stdoutContinuation = stdoutContinuation
        self.stderrContinuation = stderrContinuation

        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                stdoutContinuation.finish()
            } else {
                stdoutContinuation.yield(chunk)
            }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                stderrContinuation.finish()
            } else {
                stderrContinuation.yield(chunk)
            }
        }

        process.terminationHandler = { [weak self] finished in
            let exitCode = finished.terminationStatus
            Task { await self?.handleTermination(exitCode: exitCode, generation: generation) }
        }

        await client.setHandlers(
            notification: { [weak self] method, params in
                await self?.handleNotification(method: method, params: params)
            },
            request: { [weak self] id, method, params in
                guard let self else { return nil }
                return await self.handleAgentRequest(id: id, method: method, params: params)
            })

        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            let message = "进程启动失败：\(error.localizedDescription)"
            await teardownTransport(generation: generation)
            currentState = .failed(message)
            onEvent(.stateChanged(.failed(message)))
            return nil
        }

        expectedPumpCount = 2
        finishedPumpCount = 0
        let lineLimit = maxLineBytes
        let stdoutPump = Task { [weak self] in
            var splitter = LineSplitter(maxLineBytes: lineLimit)
            for await chunk in stdoutStream {
                for line in splitter.append(chunk) {
                    await self?.handleStdoutLine(line, generation: generation)
                }
                if splitter.overflowed { break }
            }
            if splitter.overflowed {
                await self?.failForOversizedLine(generation: generation)
            } else {
                await self?.handleStdoutEOF(generation: generation)
            }
            await self?.pumpFinished(generation: generation)
        }
        let stderrPump = Task { [weak self] in
            var splitter = LineSplitter(maxLineBytes: lineLimit)
            for await chunk in stderrStream {
                for line in splitter.append(chunk) {
                    await self?.emitStderrLine(line, generation: generation)
                }
                if splitter.overflowed { break }
            }
            await self?.pumpFinished(generation: generation)
        }
        pumpTasks = [stdoutPump, stderrPump]

        let handshake = await performHandshake(client: client, options: options,
                                               cwd: spec.currentDirectory.path)
        guard generation == sessionGeneration, !stoppedEmitted, !stopRequested else {
            return nil
        }
        switch handshake {
        case .failure(let message):
            await fail(message: message, generation: generation)
            return nil
        case .success(let info):
            sessionID = info.sessionID
            if info.created {
                emit(.sessionID(info.sessionID))
            }
            if let model = info.model {
                emit(.modelChanged(model))
            }
            currentState = .running
            emit(.stateChanged(.running))
            return generation
        }
    }

    private struct SessionInfo {
        let sessionID: String
        let created: Bool
        let model: String?
    }

    private enum HandshakeOutcome {
        case success(SessionInfo)
        case failure(String)
    }

    private func performHandshake(client: HermesACPClient,
                                  options: HermesLaunchOptions,
                                  cwd: String) async -> HandshakeOutcome {
        let initResult = await client.request(
            "initialize",
            params: [
                "protocolVersion": 1,
                "clientCapabilities": [String: Any](),
                "clientInfo": [
                    "name": "ADA-controller",
                    "version": AdaControllerVersion.value,
                ],
            ],
            timeout: options.handshakeTimeout)
        guard case .success = initResult else {
            return .failure(handshakeFailure(initResult, step: "initialize"))
        }

        let servers = mcpServerPayload(options.mcpServers)
        if let resume = options.resumeSessionID?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !resume.isEmpty {
            suppressUpdates = true
            let resumeResult = await client.request(
                "session/resume",
                params: ["cwd": cwd, "sessionId": resume, "mcpServers": servers],
                timeout: options.handshakeTimeout)
            suppressUpdates = false
            if case .success(let payload) = resumeResult {
                resumedNeedsFallback = true
                retriedPromptAfterResume = false
                return .success(SessionInfo(sessionID: resume, created: false,
                                            model: modelID(payload)))
            }
            // session/resume 失败（会话不存在等）→ 回退新建会话。
        }

        let newResult = await client.request(
            "session/new",
            params: ["cwd": cwd, "mcpServers": servers],
            timeout: options.handshakeTimeout)
        switch newResult {
        case .success(let payload):
            guard let id = payload["sessionId"] as? String, !id.isEmpty else {
                return .failure("Hermes 响应缺少 sessionId")
            }
            return .success(SessionInfo(sessionID: id, created: true, model: modelID(payload)))
        case .failure:
            return .failure(handshakeFailure(newResult, step: "session/new"))
        }
    }

    private func handshakeFailure(_ result: Result<[String: Any], HermesACPError>,
                                  step: String) -> String {
        let reason: String
        if case .failure(let error) = result {
            reason = rawMessage(error)
        } else {
            reason = "未知错误"
        }
        return "Hermes \(step) 失败：\(reason)（请确认本机 Hermes Agent / gateway 可正常启动）"
    }

    private func mcpServerPayload(_ servers: [HermesMCPServer]) -> [[String: Any]] {
        servers.map { server in
            [
                "name": server.name,
                "command": server.command,
                "args": server.args,
                "env": server.env.keys.sorted().map { key -> [String: Any] in
                    ["name": key, "value": server.env[key] ?? ""]
                },
            ]
        }
    }

    private func modelID(_ payload: [String: Any]) -> String? {
        (payload["models"] as? [String: Any])?["currentModelId"] as? String
    }

    // MARK: - 发送与轮次

    public func send(text: String, focusMachine: String?) async {
        guard currentState == .running, let client = self.client, let sid = sessionID else { return }
        guard !turnActive else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSlash = trimmed.hasPrefix("/")
        let includeContext = !contextSent && !isSlash
        turnActive = true
        turnStart = ContinuousClock.now
        turnSawNotification = false
        turnContextIncluded = includeContext
        resetStreamState()
        let blocks = promptBlocks(text: text,
                                  focusMachine: isSlash ? nil : focusMachine,
                                  includeContext: includeContext,
                                  context: options?.contextPrompt ?? "")
        let generation = sessionGeneration
        currentPromptTask = Task { [weak self] in
            await self?.runPrompt(sessionID: sid, text: text, focusMachine: focusMachine,
                                  blocks: blocks, generation: generation)
        }
        _ = client
    }

    private func promptBlocks(text: String, focusMachine: String?,
                              includeContext: Bool, context: String) -> [[String: Any]] {
        var blocks: [[String: Any]] = []
        if includeContext, !context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            blocks.append(["type": "text", "text": context])
        }
        blocks.append(["type": "text",
                       "text": AgentPromptBuilder.focusPrefixedText(text, focusMachine: focusMachine)])
        return blocks
    }

    private func runPrompt(sessionID sid: String, text: String, focusMachine: String?,
                           blocks: [[String: Any]], generation: Int) async {
        guard let client, generation == sessionGeneration else { return }
        let result = await client.requestWithoutTimeout(
            "session/prompt",
            params: ["sessionId": sid, "prompt": blocks])
        guard generation == sessionGeneration, turnActive else { return }
        switch result {
        case .failure(let error):
            if resumedNeedsFallback && !retriedPromptAfterResume {
                await fallbackAfterResume(text: text, focusMachine: focusMachine,
                                          generation: generation)
                return
            }
            finishTurnWithError(rawMessage(error))
        case .success(let response):
            let stopReason = response["stopReason"] as? String ?? "end_turn"
            if resumedNeedsFallback && !retriedPromptAfterResume
                && stopReason == "refusal" && !turnSawNotification {
                await fallbackAfterResume(text: text, focusMachine: focusMachine,
                                          generation: generation)
                return
            }
            resumedNeedsFallback = false
            if turnContextIncluded { contextSent = true }
            finishTurn(stopReason: stopReason)
        }
    }

    private func fallbackAfterResume(text: String, focusMachine: String?,
                                     generation: Int) async {
        retriedPromptAfterResume = true
        guard let client, let options else {
            finishTurnWithError("进程未就绪")
            return
        }
        let newResult = await client.request(
            "session/new",
            params: ["cwd": workspacePath, "mcpServers": mcpServerPayload(options.mcpServers)],
            timeout: options.handshakeTimeout)
        guard generation == sessionGeneration else { return }
        switch newResult {
        case .failure(let error):
            finishTurnWithError(rawMessage(error))
        case .success(let payload):
            guard let id = payload["sessionId"] as? String, !id.isEmpty else {
                finishTurnWithError("Hermes 响应缺少 sessionId")
                return
            }
            sessionID = id
            resumedNeedsFallback = false
            retriedPromptAfterResume = false
            contextSent = false
            turnContextIncluded = true
            resetStreamState()
            emit(.sessionID(id))
            if let model = modelID(payload) {
                emit(.modelChanged(model))
            }
            let blocks = promptBlocks(text: text, focusMachine: focusMachine,
                                      includeContext: true, context: options.contextPrompt)
            let result = await client.requestWithoutTimeout(
                "session/prompt",
                params: ["sessionId": id, "prompt": blocks])
            guard generation == sessionGeneration, turnActive else { return }
            switch result {
            case .failure(let error):
                finishTurnWithError(rawMessage(error))
            case .success(let response):
                contextSent = true
                finishTurn(stopReason: response["stopReason"] as? String ?? "end_turn")
            }
        }
    }

    private func finishTurn(stopReason: String) {
        flushSegments()
        let duration = elapsedMilliseconds()
        let summary: String
        switch stopReason {
        case "end_turn": summary = "完成"
        case "cancelled": summary = "已中断"
        case "refusal": summary = "拒绝回答"
        default: summary = stopReason
        }
        turnActive = false
        turnStart = nil
        turnContextIncluded = false
        emit(.item(.event(.result(isError: false, summary: summary, costUSD: nil,
                                  durationMs: duration, sessionID: sessionID))))
    }

    private func finishTurnWithError(_ message: String) {
        flushSegments()
        let duration = elapsedMilliseconds()
        turnActive = false
        turnStart = nil
        turnContextIncluded = false
        emit(.item(.event(.result(isError: true, summary: "Hermes 错误：\(message)",
                                  costUSD: nil, durationMs: duration, sessionID: sessionID))))
    }

    private func elapsedMilliseconds() -> Int {
        guard let turnStart else { return 0 }
        return Int((ContinuousClock.now - turnStart).components.seconds * 1000)
    }

    private func rawMessage(_ error: HermesACPError) -> String {
        switch error {
        case .processExited: return "进程已退出"
        case .timeout: return "请求超时"
        case .rpc(_, let message): return message
        case .invalidResponse(let detail): return detail
        }
    }

    // MARK: - 控制

    @discardableResult
    public func interrupt() async -> Bool {
        guard currentState == .running, let client, let sid = sessionID else { return false }
        await client.notify("session/cancel", params: ["sessionId": sid])
        return true
    }

    @discardableResult
    public func setModel(_ model: String) async -> Bool {
        guard currentState == .running, let client, let sid = sessionID else { return false }
        let result = await client.request("session/set_model",
                                          params: ["sessionId": sid, "modelId": model],
                                          timeout: requestTimeout)
        guard case .success = result else { return false }
        emit(.modelChanged(model))
        return true
    }

    @discardableResult
    public func setPermissionMode(_ mode: PermissionMode) async -> Bool {
        guard currentState == .running, let client, let sid = sessionID else { return false }
        let modeID: String
        switch mode {
        case .ask: modeID = "default"
        case .acceptEdits: modeID = "accept_edits"
        case .bypass, .auto: modeID = "dont_ask"
        }
        let result = await client.request("session/set_mode",
                                          params: ["sessionId": sid, "modeId": modeID],
                                          timeout: requestTimeout)
        guard case .success = result else { return false }
        return true
    }

    // MARK: - stdout 与通知

    private func handleStdoutLine(_ line: Data, generation: Int) async {
        guard generation == sessionGeneration, let client else { return }
        await client.handleLine(line)
    }

    private func handleNotification(method: String, params: [String: Any]) async {
        guard method == "session/update" else { return }
        guard let sid = params["sessionId"] as? String, sid == sessionID else { return }
        if suppressUpdates { return }
        if turnActive { turnSawNotification = true }
        guard let update = params["update"] as? [String: Any],
              let kind = update["sessionUpdate"] as? String else { return }
        switch kind {
        case "agent_message_chunk":
            handleChunk(update, thought: false)
        case "agent_thought_chunk":
            handleChunk(update, thought: true)
        case "tool_call":
            handleToolCall(update)
        case "tool_call_update":
            handleToolCallUpdate(update)
        default:
            emitRawUpdate(kind)
        }
    }

    private func handleToolCall(_ update: [String: Any]) {
        flushSegments()
        guard let id = nonEmptyString(update["toolCallId"]) ?? nonEmptyString(update["id"]) else {
            return
        }
        let name = nonEmptyString(update["title"])
            ?? nonEmptyString(update["kind"]) ?? "tool"
        let inputJSON = compactJSON(update["rawInput"]) ?? "{}"
        toolNames[id] = name
        toolStartTimes[id] = ContinuousClock.now
        emit(.item(.event(.toolUse(id: id, name: name, inputJSON: inputJSON))))
    }

    private func handleToolCallUpdate(_ update: [String: Any]) {
        guard let id = nonEmptyString(update["toolCallId"]) ?? nonEmptyString(update["id"]) else {
            return
        }
        if let title = nonEmptyString(update["title"]) {
            toolNames[id] = title
        }
        let status = update["status"] as? String ?? ""
        switch status {
        case "pending", "in_progress":
            let name = toolNames[id] ?? "tool"
            let elapsed = toolStartTimes[id].map {
                Int((ContinuousClock.now - $0).components.seconds)
            } ?? 0
            emit(.item(.event(.toolProgress(id: id, name: name, elapsedSeconds: elapsed))))
        case "completed", "failed":
            guard !completedToolIDs.contains(id) else { return }
            completedToolIDs.insert(id)
            toolStartTimes.removeValue(forKey: id)
            let output = toolOutputText(update)
            emit(.item(.event(.toolResult(id: id, output: output,
                                          isError: status == "failed"))))
        default:
            break
        }
    }

    private func toolOutputText(_ update: [String: Any]) -> String {
        if let raw = update["rawOutput"], !(raw is NSNull) {
            if let text = raw as? String { return text }
            if let json = compactJSON(raw) { return json }
            return String(describing: raw)
        }
        if let blocks = update["content"] as? [[String: Any]] {
            var texts: [String] = []
            for block in blocks {
                if block["type"] as? String == "text", let text = block["text"] as? String {
                    texts.append(text)
                } else if let inner = block["content"] as? [String: Any],
                          inner["type"] as? String == "text",
                          let text = inner["text"] as? String {
                    texts.append(text)
                }
            }
            return texts.joined(separator: "\n")
        }
        return ""
    }

    private func nonEmptyString(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func compactJSON(_ value: Any?) -> String? {
        guard let value, JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value,
                                                     options: [.sortedKeys]) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func handleChunk(_ update: [String: Any], thought: Bool) {
        guard let content = update["content"] as? [String: Any],
              content["type"] as? String == "text",
              let text = content["text"] as? String, !text.isEmpty else { return }
        let messageID = update["messageId"] as? String
        if let messageID, let current = currentMessageID, messageID != current {
            flushSegments()
        }
        if let messageID {
            currentMessageID = messageID
        }
        if thought {
            if !currentText.isEmpty { flushText() }
            currentThinking += text
            emit(.item(.event(.thinkingDelta(text))))
        } else {
            if !currentThinking.isEmpty { flushThinking() }
            currentText += text
            emit(.item(.event(.textDelta(text))))
        }
    }

    private func emitRawUpdate(_ kind: String) {
        emit(.item(.event(.system(subtype: "acp_\(kind)", sessionID: nil))))
    }

    private func flushSegments() {
        flushThinking()
        flushText()
        currentMessageID = nil
    }

    private func flushText() {
        let text = currentText
        currentText = ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        emit(.item(.event(.assistantText(text))))
    }

    private func flushThinking() {
        let text = currentThinking
        currentThinking = ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        emit(.item(.event(.assistantThinking(text))))
    }

    private func resetStreamState() {
        currentText = ""
        currentThinking = ""
        currentMessageID = nil
        toolNames = [:]
        toolStartTimes = [:]
        completedToolIDs = []
    }

    private func handleAgentRequest(id: Int, method: String,
                                    params: [String: Any]) async -> HermesACPClient.Reply? {
        guard method == "session/request_permission" else { return nil }
        guard let toolCall = params["toolCall"] as? [String: Any],
              let options = params["options"] as? [[String: Any]] else {
            return .result(["outcome": ["outcome": "cancelled"]])
        }
        // 澄清问题卡片（选项含 skip 或 choice-*）：直接回 skip，不套用允许规则。
        if options.contains(where: { ($0["optionId"] as? String) == "skip" }) {
            return .result(["outcome": ["outcome": "selected", "optionId": "skip"]])
        }
        let autoApprove = options_autoApprove()
        if autoApprove {
            guard let optionID = chooseAutoAllow(options) else {
                return .result(["outcome": ["outcome": "cancelled"]])
            }
            return .result(["outcome": ["outcome": "selected", "optionId": optionID]])
        }
        let requestID = "acp-\(id)"
        let title = nonEmptyString(toolCall["title"])
            ?? nonEmptyString(toolCall["kind"]) ?? "Hermes 工具"
        // 会话允许规则绑定规范化的工具类型与参数签名：仅复用自报标题无法
        // 自动放行不同操作（rawInput 变化后必须重新询问用户）。
        let kind = nonEmptyString(toolCall["kind"]) ?? "other"
        let rawInput = compactJSON(toolCall["rawInput"]) ?? "null"
        let request = PermissionRequest(
            id: requestID,
            toolName: title,
            inputJSON: compactJSON(toolCall["rawInput"]) ?? "{}",
            toolUseID: toolCall["toolCallId"] as? String,
            requestedAt: Date(),
            allowRuleKey: "\(kind)|\(rawInput)")
        pendingPermissionRPCIDs.insert(id)
        let decision = await prompting.ask(request)
        pendingPermissionRPCIDs.remove(id)
        guard let optionID = chooseOption(for: decision.choice, options: options) else {
            return .result(["outcome": ["outcome": "cancelled"]])
        }
        return .result(["outcome": ["outcome": "selected", "optionId": optionID]])
    }

    private func options_autoApprove() -> Bool {
        self.options?.autoApprovePermissions ?? true
    }

    private func chooseAutoAllow(_ options: [[String: Any]]) -> String? {
        if let option = options.first(where: { ($0["optionId"] as? String) == "allow_session" }) {
            return option["optionId"] as? String
        }
        if let option = options.first(where: { ($0["kind"] as? String) == "allow_once" }) {
            return option["optionId"] as? String
        }
        return options.first {
            ($0["kind"] as? String)?.hasPrefix("allow") == true
        }?["optionId"] as? String
    }

    private func chooseOption(for choice: PermissionPromptChoice,
                              options: [[String: Any]]) -> String? {
        func kind(_ option: [String: Any]) -> String { option["kind"] as? String ?? "" }
        func optionID(_ option: [String: Any]) -> String? { option["optionId"] as? String }
        switch choice {
        case .allowOnce:
            if let option = options.first(where: { kind($0) == "allow_once" }) {
                return optionID(option)
            }
            // 没有 allow_once 时 fail closed，绝不回退到 allow_always/session。
            return nil
        case .allowSession:
            if let option = options.first(where: { optionID($0) == "allow_session" }) {
                return optionID(option)
            }
            return options.first { kind($0).hasPrefix("allow") }.flatMap(optionID)
        case .deny:
            if let option = options.first(where: { optionID($0) == "deny" }) {
                return optionID(option)
            }
            return options.first { kind($0).hasPrefix("reject") }.flatMap(optionID)
        }
    }

    private func emitStderrLine(_ line: Data, generation: Int) {
        guard generation == sessionGeneration else { return }
        emit(.stderrLine(String(decoding: line, as: UTF8.self)))
    }

    private func pumpFinished(generation: Int) {
        guard generation == sessionGeneration else { return }
        finishedPumpCount += 1
    }

    private func handleStdoutEOF(generation: Int) async {
        guard generation == sessionGeneration else { return }
        guard !stoppedEmitted, currentState == .running || currentState == .starting else {
            cleanupStreams()
            return
        }
        try? await Task.sleep(for: .milliseconds(200))
        if Task.isCancelled { return }
        guard generation == sessionGeneration else { return }
        guard !stoppedEmitted else {
            cleanupStreams()
            return
        }
        await finishStopped(exitCode: nil, generation: generation)
        guard generation == sessionGeneration else { return }
        cleanupStreams()
    }

    private func failForOversizedLine(generation: Int) async {
        guard generation == sessionGeneration,
              currentState == .running || currentState == .starting,
              !stoppedEmitted else { return }
        stoppedEmitted = true
        let message = "Hermes stdout 单行超过 "
            + "\(maxLineBytes / (1 << 20) == 0 ? 1 : maxLineBytes / (1 << 20)) MiB，已终止会话"
        currentState = .failed(message)
        emit(.stateChanged(.failed(message)))
        await cancelPendingPermissions()
        if let client { await client.failAllPending(.processExited) }
        let writer = stdinWriter
        stdinWriter = nil
        if let process, process.isRunning {
            process.terminate()
            let exited = await pollUntilExited(process, seconds: 1)
            if !exited, process.isRunning, process.processIdentifier > 0 {
                kill(process.processIdentifier, SIGKILL)
                _ = await pollUntilExited(process, seconds: 1)
            }
        }
        if let writer { await writer.close() }
        await teardownTransport(generation: generation)
    }

    private func fail(message: String, generation: Int) async {
        guard generation == sessionGeneration, !stoppedEmitted else { return }
        stoppedEmitted = true
        await cancelPendingPermissions()
        if let client { await client.failAllPending(.processExited) }
        let writer = stdinWriter
        stdinWriter = nil
        if let process, process.isRunning {
            process.terminate()
            let exited = await pollUntilExited(process, seconds: 1)
            if !exited, process.isRunning, process.processIdentifier > 0 {
                kill(process.processIdentifier, SIGKILL)
                _ = await pollUntilExited(process, seconds: 1)
            }
        }
        if let writer { await writer.close() }
        currentState = .failed(message)
        emit(.stateChanged(.failed(message)))
        await teardownTransport(generation: generation)
    }

    // MARK: - 停止与清理

    private func handleTermination(exitCode: Int32, generation: Int) async {
        await finishStopped(exitCode: exitCode, generation: generation)
    }

    private func finishStopped(exitCode: Int32?, generation: Int) async {
        guard generation == sessionGeneration else { return }
        guard !stoppedEmitted else { return }
        stoppedEmitted = true
        if turnActive && !stopRequested {
            flushSegments()
            let duration = elapsedMilliseconds()
            let codeText = exitCode.map { "退出码 \($0)" } ?? "退出码未知"
            turnActive = false
            turnStart = nil
            turnContextIncluded = false
            emit(.item(.event(.result(isError: true,
                                      summary: "Hermes 进程已退出（\(codeText)）",
                                      costUSD: nil, durationMs: duration,
                                      sessionID: sessionID))))
        } else {
            turnActive = false
            turnStart = nil
            turnContextIncluded = false
        }
        currentState = .stopped(exitCode: exitCode)
        emit(.stateChanged(.stopped(exitCode: exitCode)))
        process?.terminationHandler = nil
        await cancelPendingPermissions()
        if let client { await client.failAllPending(.processExited) }
        let writer = stdinWriter
        stdinWriter = nil
        if let writer { await writer.close() }
    }

    private func cancelPendingPermissions() async {
        let ids = pendingPermissionRPCIDs
        pendingPermissionRPCIDs.removeAll()
        for id in ids {
            await prompting.cancel("acp-\(id)")
        }
    }

    public func stop(expectedSession: Int? = nil) async {
        if let expectedSession, expectedSession != sessionGeneration { return }
        stopRequested = true
        guard let process else { return }
        let generation = sessionGeneration
        await cancelPendingPermissions()

        let writer = stdinWriter
        stdinWriter = nil
        if let writer { await writer.close() }
        if await pollUntilExited(process, seconds: 5) {
            await waitForPumpsToDrain(generation: generation)
            await finishStopped(exitCode: safeExitCode(of: process), generation: generation)
            await teardownTransport(generation: generation)
            return
        }
        if process.isRunning { process.terminate() }
        if await pollUntilExited(process, seconds: 1) {
            await waitForPumpsToDrain(generation: generation)
            await finishStopped(exitCode: safeExitCode(of: process), generation: generation)
            await teardownTransport(generation: generation)
            return
        }
        let pid = process.processIdentifier
        if pid > 0 { kill(pid, SIGKILL) }
        _ = await pollUntilExited(process, seconds: 1)
        await waitForPumpsToDrain(generation: generation)
        await finishStopped(exitCode: safeExitCode(of: process), generation: generation)
        await teardownTransport(generation: generation)
    }

    private func waitForPumpsToDrain(generation: Int,
                                     timeout: Duration = .seconds(1)) async {
        guard generation == sessionGeneration else { return }
        let expected = expectedPumpCount
        guard expected > 0 else { return }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while finishedPumpCount < expected, ContinuousClock.now < deadline {
            if Task.isCancelled { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func cleanupStreams() {
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        stdoutContinuation?.finish()
        stderrContinuation?.finish()
        stdoutContinuation = nil
        stderrContinuation = nil
        for task in pumpTasks { task.cancel() }
        pumpTasks.removeAll()
    }

    private func teardownTransport(generation: Int? = nil) async {
        if let generation, generation != sessionGeneration { return }
        cleanupStreams()
        process?.terminationHandler = nil
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        stderrPipe = nil
        stdoutContinuation = nil
        stderrContinuation = nil
        stdinWriter = nil
        client = nil
        currentPromptTask?.cancel()
        currentPromptTask = nil
        pendingPermissionRPCIDs.removeAll()
    }

    private func pollUntilExited(_ process: Process, seconds: TimeInterval) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < deadline {
            if !process.isRunning { return true }
            if Task.isCancelled { return !process.isRunning }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return !process.isRunning
    }

    private func safeExitCode(of process: Process) -> Int32? {
        process.isRunning ? nil : process.terminationStatus
    }

    private func emit(_ event: ClaudeProcessEvent) {
        eventSink?(event)
    }
}

/// 串行写 stdin 的小 actor；已关闭或写入失败时安静放弃。
private actor HermesStdinWriter {
    private let handle: FileHandle
    private var closed = false

    init(handle: FileHandle) {
        self.handle = handle
    }

    func write(_ data: Data) {
        guard !closed else { return }
        do {
            try handle.write(contentsOf: data)
        } catch {
            closed = true
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        try? handle.close()
    }
}
