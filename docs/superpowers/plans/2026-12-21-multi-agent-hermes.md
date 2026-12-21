# 控制端多智能体选择（Claude / Hermes）实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 在 ADA-controller 中按会话选择 Claude 或 Hermes 作为后台智能体，Hermes 会话与 Claude 一样支持绑定被控机器、ada-mcp 远程工具（含逐次确认）、直连审批、转录恢复与统一界面。

**Architecture:** 新增 `HermesProcessService` / `HermesACPClient`（ACP stdio JSON-RPC 2.0），把 ACP 通知翻译为现有 `ClaudeProcessEvent` / `ClaudeEvent`，`ChatController` 按 `ChatSession.agentKind` 路由到 Claude 或 Hermes 服务；绑定的 `ada-mcp` helper 配置对两者共用，另在 helper 侧增加 `requireRelayApproval` 经现有审批 socket 实现远程工具逐次确认。

**Tech Stack:** Swift 5 / SwiftUI / macOS 14+，XcodeGen + xcodebuild + XCTest；ada-mcp（Swift）；测试用 `/bin/sh` 与 `/usr/bin/python3` 假 ACP 对端脚本。

**Spec:** `docs/superpowers/specs/2026-12-21-multi-agent-hermes-design.md`

## Global Constraints

- 仅修改 ADA-controller（Core / UI / ada-mcp 与测试）及文档；不改 relay、agent、`protocol.md`。
- 不改 Claude 现有 stream-json 参数与行为；`ClaudeArgumentsBuilder.systemPrompt` 输出逐字节不变。
- 旧转录（无 `agentKind` / `hermesSessionID`）解码为 `.claude` / nil；旧配置（无 `defaultAgent` / `hermesBinaryPath`）解码为 `.claude` / nil；旧 helper 配置（无 `requireRelayApproval`）解码为 false，仅 true 时编码写出。
- 安全失败（fail closed）：未知/超时/撤回的权限一律拒绝或 `cancelled`；澄清卡片只回 `skip`；未批准的远程工具不触达 relay；未绑定机器被拒。
- 无 `try!` / `as!`；中文用户可见错误文案；日志/错误消息不含 token。
- 所有异步等待在有界超时内；`.stopped` 恰好一次。
- 子进程 stdout 为协议通道，stderr 用于诊断；单行上限沿用 `NDJSONLimits.maxLineBytes`。
- 每完成一个任务：核心层测试通过后提交（提交信息见各任务末步）。

## Review Focus

- Hermes 对端不发 `messageId`（旧实现）：流式文本仍须在 `tool_call` 前与轮次结束时提交，不丢、不重复。
- 纯空白/空 chunk 段、思考后接文本：不得产出空消息，也不得把同一段文本重复提交。
- `session/resume` 在响应前回放整段历史：不得在 ADA 转录里产生重复工具卡片或重复助手消息（回放窗口内全部丢弃）。
- `session/request_permission` 的澄清卡片（选项 `choice-N` / `skip`）在自动放行与人工确认两种模式下都必须回 `skip`，不得自动选 `choice-0` 或弹允许/拒绝 sheet。
- 非法/超长 ACP 行、未知 agent→client 方法：不崩溃；未知方法回 `-32601`；超长行以 `.failed` 收尾。
- 未绑定机器的 `relayTool` 审批申请、会话结束后到达的申请：必须拒绝且 helper 不执行；helper 未获批准不得触达 relay。

---

### Task 1: 会话模型与配置（AgentKind / hermesSessionID / defaultAgent / hermesBinaryPath）

**Files:**
- Modify: `ADA-controller/Sources/AdaControllerCore/Models/ChatModels.swift`
- Modify: `ADA-controller/Sources/AdaControllerCore/Models/AppConfig.swift`
- Test: `ADA-controller/Tests/AdaControllerCoreTests/AgentModelsTests.swift`（新建）

**Interfaces:**
- Produces:
  - `public enum AgentKind: String, Codable, Sendable, CaseIterable { case claude, hermes }`，`displayName: String`（`"Claude"`/`"Hermes"`），`logSource: String`（`rawValue`）
  - `ChatSession.agentKind: AgentKind`（默认 `.claude`），`ChatSession.hermesSessionID: String?`
  - `AppConfig.defaultAgent: AgentKind`（默认 `.claude`），`AppConfig.hermesBinaryPath: String?`
  - 两者的 `init(...)` 末尾追加带默认值的新参数；`ChatSession.init(from:)` 用 `decodeIfPresent`，`encode` 写出 `agentKind`、`encodeIfPresent(hermesSessionID)`；`AppConfig` 同理 `encodeIfPresent(hermesBinaryPath)` 且始终写出 `defaultAgent`。

- [ ] **Step 1: 写失败测试** `AgentModelsTests.swift`

```swift
final class AgentModelsTests: XCTestCase {
    func testAgentKindRawValuesAndDisplay() {
        XCTAssertEqual(AgentKind.allCases, [.claude, .hermes])
        XCTAssertEqual(AgentKind.claude.displayName, "Claude")
        XCTAssertEqual(AgentKind.hermes.displayName, "Hermes")
        XCTAssertEqual(AgentKind.hermes.logSource, "hermes")
    }
    func testChatSessionRoundTripPreservesAgentFields() throws { /* agentKind .hermes + hermesSessionID "h-1" 编解码往返相等 */ }
    func testLegacySessionJSONDefaultsToClaude() throws { /* 手写无 agentKind/hermesSessionID 的 JSON，解码后 .claude 且 hermesSessionID nil */ }
    func testAppConfigRoundTripAndDefaults() throws { /* 默认 .claude / nil；设置 .hermes + path 往返；旧 JSON 解码默认值 */ }
}
```

- [ ] **Step 2: 运行确认失败**

Run: `cd ADA-controller && xcodegen generate && xcodebuild -project ADA-controller.xcodeproj -scheme AdaControllerApp -derivedDataPath ../build/ada-controller test -only-testing:AdaControllerCoreTests/AgentModelsTests`
Expected: 编译失败（`AgentKind` 未定义）。

- [ ] **Step 3: 实现**

在 `ChatModels.swift` 新增 `AgentKind`；`ChatSession` 增加两字段、CodingKeys、decode/encode、init 默认参数（追加到 `sessionLogDirectory` 之后）。在 `AppConfig.swift` 同样追加两字段及编解码。

- [ ] **Step 4: 运行通过**（命令同 Step 2，Expected: PASS）

- [ ] **Step 5: Commit**

```bash
git add ADA-controller/Sources/AdaControllerCore/Models/ChatModels.swift ADA-controller/Sources/AdaControllerCore/Models/AppConfig.swift ADA-controller/Tests/AdaControllerCoreTests/AgentModelsTests.swift
git commit -m "feat(controller): 会话模型与配置支持 Hermes 智能体"
```

---

### Task 2: AgentPromptBuilder（共用上下文/系统提示）

**Files:**
- Create: `ADA-controller/Sources/AdaControllerCore/Services/AgentPromptBuilder.swift`
- Modify: `ADA-controller/Sources/AdaControllerCore/Services/ClaudeArgumentsBuilder.swift`
- Modify: `ADA-controller/Sources/AdaControllerCore/Services/UserTurnEncoder.swift`
- Test: `ADA-controller/Tests/AdaControllerCoreTests/AgentPromptBuilderTests.swift`（新建）

**Interfaces:**
- Produces:
  - `AgentPromptBuilder.systemPrompt(agent: AgentKind, boundMachines: [String], hasDirectMachines: Bool, customSystemPrompt: String?) -> String`
  - `AgentPromptBuilder.focusPrefixedText(_ text: String, focusMachine: String?) -> String`
- Claude 分支输出与现 `ClaudeArgumentsBuilder.systemPrompt(for:)` **逐字节一致**（含 `mcp__ada__*（例如 mcp__ada__exec、mcp__ada__file_read）` 文案）。
- Hermes 分支：首行中文要求、本机/绑定说明、机器清单、直连提示、自定义提示与 Claude 同义；绑定分支的远程工具一行改为不提 `mcp__ada__*` 前缀：`"所有远程操作必须使用 ada 的远程 MCP 工具（工具名以 mcp__ 开头且包含 ada，例如 exec、file_read、file_stat 等），并在参数中显式提供 machine 指定目标机器；不要假设本机就是目标机器。"`
- `ClaudeArgumentsBuilder.systemPrompt(for:)` 改为委托 `AgentPromptBuilder`；`UserTurnEncoder` 的前缀拼接改用 `AgentPromptBuilder.focusPrefixedText`。

- [ ] **Step 1: 写失败测试** `AgentPromptBuilderTests.swift`

```swift
func testClaudeLocalPromptUnchanged() // claude + [] : 含 "mcp" 无关的既有本机文案，不含 "mcp__ada__*"，含中文要求首行
func testClaudeBoundPromptKeepsMcpAdaWording() // 含 "mcp__ada__*（例如 mcp__ada__exec、mcp__ada__file_read）" 与 "- win-pc"
func testHermesBoundPromptAvoidsHardcodedPrefix() // 含 "mcp__"、"包含 ada"、"- win-pc"、自定义提示；不含 "mcp__ada__*"
func testHermesLocalPromptMentionsLocalOnly() // 含 "本会话未绑定任何被控机器"
func testFocusPrefixAppliedOnlyWhenMachineNonEmpty() // "[控制端上下文] 当前关注机器：win-pc\n\nhi" / 空白机器返回原文
```

- [ ] **Step 2: 运行确认失败**

Run: `cd ADA-controller && xcodebuild ... test -only-testing:AdaControllerCoreTests/AgentPromptBuilderTests -only-testing:AdaControllerCoreTests/ClaudeArgumentsBuilderTests -only-testing:AdaControllerCoreTests/UserTurnEncoderTests`
Expected: 编译失败（`AgentPromptBuilder` 未定义）。

- [ ] **Step 3: 实现**（按 Interfaces；复用 `MachineNames.normalized` 与现有去空白逻辑）

- [ ] **Step 4: 新旧测试全部通过**（同 Step 2，Expected: PASS；既有 ClaudeArgumentsBuilder/UserTurnEncoder 测试不改应全过）

- [ ] **Step 5: Commit**

```bash
git add ADA-controller/Sources/AdaControllerCore/Services/AgentPromptBuilder.swift ADA-controller/Sources/AdaControllerCore/Services/ClaudeArgumentsBuilder.swift ADA-controller/Sources/AdaControllerCore/Services/UserTurnEncoder.swift ADA-controller/Tests/AdaControllerCoreTests/AgentPromptBuilderTests.swift
git commit -m "refactor(controller): 抽取共用智能体提示构造并支持 Hermes 文案"
```

---

### Task 3: HermesBinaryLocator

**Files:**
- Create: `ADA-controller/Sources/AdaControllerCore/Services/HermesBinaryLocator.swift`
- Test: `ADA-controller/Tests/AdaControllerCoreTests/HermesBinaryLocatorTests.swift`（新建）

**Interfaces:**
- Produces: `public struct HermesBinaryLocator: Sendable`
  - `init(candidates: [URL]? = nil, versionProbe: (@Sendable (URL) async -> String?)? = nil)`
  - `func locate(explicitPath: String?) async -> URL?`
  - `func version(at url: URL) async -> String?`
- 发现顺序同 spec §4：显式可执行路径 → 注入候选链 → PATH 下 `hermes-acp` → `~/.local/bin/hermes-acp` → `/Applications/Hermes Agent.app/Contents/Resources/agent-payload/bin/hermes-acp` → `/opt/homebrew/bin/hermes-acp` → `/usr/local/bin/hermes-acp` → `/bin/zsh -lc 'command -v hermes-acp'`。
- `version(at:)` 运行 `--version`（`ProcessRunner`，5 秒），取 trim 后首个空白 token。

- [ ] **Step 1: 写失败测试** `HermesBinaryLocatorTests.swift`（对照 `ClaudeBinaryLocatorTests` 的写法）

```swift
func testExplicitPathWins() // 两个可执行文件，explicit 指向第一个
func testFallsBackToCandidateChain() // explicit 空/不存在 → candidates 第一个可执行
func testIgnoresNonExecutableCandidates()
func testVersionParsesFirstToken() // 假脚本 echo "1.0.8+abc (Hermes)" → "1.0.8+abc"
func testVersionReturnsNilOnFailure()
```

- [ ] **Step 2: 运行确认失败**（`-only-testing:AdaControllerCoreTests/HermesBinaryLocatorTests`）

- [ ] **Step 3: 实现** `HermesBinaryLocator.swift`（结构对齐 `ClaudeBinaryLocator.swift`）

- [ ] **Step 4: 运行通过**

- [ ] **Step 5: Commit**

```bash
git add ADA-controller/Sources/AdaControllerCore/Services/HermesBinaryLocator.swift ADA-controller/Tests/AdaControllerCoreTests/HermesBinaryLocatorTests.swift
git commit -m "feat(controller): 增加 hermes-acp 可执行文件定位"
```

---

### Task 4: HermesACPClient（JSON-RPC 2.0 NDJSON 客户端）

**Files:**
- Create: `ADA-controller/Sources/AdaControllerCore/Services/HermesACPClient.swift`
- Test: `ADA-controller/Tests/AdaControllerCoreTests/HermesACPClientTests.swift`（新建）

**Interfaces:**
- Produces:

```swift
public enum HermesACPError: Error, Equatable, Sendable {
    case processExited
    case timeout
    case rpc(code: Int, message: String)
    case invalidResponse(String)
}
public actor HermesACPClient {
    public enum Reply: Sendable { case result([String: Any]); case error(code: Int, message: String) }
    public typealias NotificationHandler = @Sendable (String, [String: Any]) async -> Void
    public typealias RequestHandler = @Sendable (Int, String, [String: Any]) async -> Reply?
    public init(write: @escaping @Sendable (Data) async -> Void, defaultTimeout: TimeInterval = 5)
    public func setHandlers(notification: @escaping NotificationHandler,
                            request: @escaping RequestHandler) async
    public func request(_ method: String, params: [String: Any],
                        timeout: TimeInterval? = nil) async -> Result<[String: Any], HermesACPError>
    public func notify(_ method: String, params: [String: Any]) async
    public func handleLine(_ line: Data) async
    public func failAllPending(_ error: HermesACPError) async
}
```

- 请求 id 从 1 递增；写出每行紧凑 JSON + `\n`（可复用 `JSONLineCodec`）。
- `handleLine` 分类：有 `id` 且有 `method` → 调 `request` 处理器；`Reply?` 为 nil 时自动写出 `-32601` 错误响应；无 `id` 且有 `method` → 调 `notification` 处理器并 await；有 `id` 无 `method` → 按 `result`/`error` 恢复等待中的 `request`；非法行忽略（不抛错、不崩溃）。
- 每个 `request` 启动超时任务，超时返回 `.failure(.timeout)` 并移除挂起项，迟到响应被忽略。

- [ ] **Step 1: 写失败测试** `HermesACPClientTests.swift`

```swift
func testRequestWritesNDJSONAndResolvesMatchingID() // 断言写出含 "jsonrpc":"2.0","id":1,"method":"initialize" 且以 \n 结尾；喂入 id=1 result 后返回该 result
func testConcurrentRequestsMatchByIDOutOfOrder()
func testRPCErrorMapsToFailure() // {"error":{"code":-32601,"message":"Method not found"}} → .rpc(…)
func testNotificationInvokesHandler()
func testUnknownRequestGetsMethodNotFound() // handler 返回 nil → 写出 id 相同、error.code == -32601 的一行
func testRequestTimeoutReturnsTimeout() // defaultTimeout 0.05s
func testHandlerReplyIsWrittenAsResponse()
func testInvalidLineIsIgnored()
func testFailAllPendingResolvesProcessExited()
```

- [ ] **Step 2: 运行确认失败**（`-only-testing:AdaControllerCoreTests/HermesACPClientTests`）

- [ ] **Step 3: 实现** `HermesACPClient.swift`（actor；checked continuation 挂起请求；无 `try!`/`as!`）

- [ ] **Step 4: 运行通过**

- [ ] **Step 5: Commit**

```bash
git add ADA-controller/Sources/AdaControllerCore/Services/HermesACPClient.swift ADA-controller/Tests/AdaControllerCoreTests/HermesACPClientTests.swift
git commit -m "feat(controller): 增加 ACP JSON-RPC 客户端"
```

---

### Task 5: HermesProcessService 基础（握手、恢复、发送、中断、停止）

**Files:**
- Create: `ADA-controller/Sources/AdaControllerCore/Services/HermesProcessService.swift`
- Modify: `ADA-controller/Sources/AdaControllerCore/Services/ClaudeProcessService.swift`（`ClaudeProcessEvent` 增加 `.modelChanged(String?)`）
- Test: `ADA-controller/Tests/AdaControllerCoreTests/HermesProcessServiceTests.swift`（新建）
- Test helper: `ADA-controller/Tests/AdaControllerCoreTests/FakeHermesAgent.swift`（新建，测试专用脚本生成器）

**Interfaces:**
- Produces:

```swift
public struct HermesMCPServer: Equatable, Sendable {
    public var name: String; public var command: String; public var args: [String]; public var env: [String: String]
    public init(name: String, command: String, args: [String], env: [String: String] = [:])
}
public struct HermesLaunchOptions: Equatable, Sendable {
    public var resumeSessionID: String?
    public var mcpServers: [HermesMCPServer]
    public var contextPrompt: String
    public var autoApprovePermissions: Bool
    public var handshakeTimeout: TimeInterval
    public init(resumeSessionID: String? = nil, mcpServers: [HermesMCPServer] = [],
                contextPrompt: String = "", autoApprovePermissions: Bool = true,
                handshakeTimeout: TimeInterval = 60)
}
public actor HermesProcessService {
    public init(prompting: any PermissionPrompting, requestTimeout: TimeInterval = 5)
    public var state: ClaudeProcessState { get }
    @discardableResult
    public func start(_ spec: LaunchSpec, options: HermesLaunchOptions,
                      onEvent: @escaping @Sendable (ClaudeProcessEvent) -> Void) async -> Int?
    public func send(text: String, focusMachine: String?) async
    @discardableResult public func interrupt() async -> Bool
    @discardableResult public func setModel(_ model: String) async -> Bool
    @discardableResult public func setPermissionMode(_ mode: PermissionMode) async -> Bool
    public func stop(expectedSession: Int? = nil) async
}
```

- `ClaudeProcessEvent` 新增 `case modelChanged(String?)`（既有 `switch` 处补分支；Claude 服务不发送）。
- 握手在 `start` 内完成：`initialize`（`protocolVersion: 1, clientCapabilities: [:], clientInfo: {name: "ADA-controller", version: Version.current}`，版本取 `Version.swift` 现有常量）→ 有 `resumeSessionID` 发 `session/resume` `{cwd, sessionId, mcpServers}`，否则 `session/new` `{cwd, mcpServers}`；`mcpServers` 编码 `[{"name","command","args","env":[{"name","value"}]}]`；新建/回退用响应 `sessionId` 发 `.sessionID(id)`；响应有 `models.currentModelId` 发 `.modelChanged`；随后 `.stateChanged(.running)`。失败/超时（`handshakeTimeout`）终止进程并发 `.stateChanged(.failed(中文文案))` 返回 nil。
- 恢复回放抑制：从发出 `session/resume` 到其响应返回，丢弃该会话全部 `session/update` 通知。
- 恢复回退：`session/resume` 返回错误，或恢复后首条 `session/prompt` 返回错误 / 无任何通知且 `stopReason == "refusal"` → 改发 `session/new`（同 cwd/mcpServers），发 `.sessionID(新 id)`，重发该条 prompt 一次（新会话附上下文块）；重试仍失败按普通错误结束轮次。
- `send`：`session/prompt` `{sessionId, prompt:[blocks]}`；上下文块仅本进程会话首轮附带（`contextSent`），用户文本块用 `AgentPromptBuilder.focusPrefixedText(text, focusMachine: focusMachine)`；用户文本以 `/` 开头时本次不附上下文且不消耗首轮标记；`prompt` 请求无超时（等待整轮）。
- `interrupt`：通知 `session/cancel` `{sessionId}`，运行中且写出成功返回 true。
- `setModel`：`session/set_model` `{sessionId, modelId}` 成功返回 true 并发 `.modelChanged(model)`。
- `setPermissionMode`：`ask→default`、`acceptEdits→accept_edits`、`bypass/auto→dont_ask`，`session/set_mode` `{sessionId, modeId}`，成功返回 true。
- `stop`：同 `ClaudeProcessService.stop` 有界流程（关 stdin → 5s → SIGTERM → 1s → SIGKILL），代际保护，`.stopped` 恰好一次；stdout EOF 先到时等 200ms 终态回调；超长行以 `.failed` 收尾；stderr 逐行 `.stderrLine`。
- 测试假对端：`FakeHermesAgent.makeScript(scenario:)` 用 `/usr/bin/python3` 写临时脚本，逐行读 stdin JSON、按 `method` 回复，并把收到的请求追加到 `requests.log`（每行 JSON）；场景参数支持：`resumeError`（对 `session/resume` 回 error）、`resumeReplay`（响应前发若干 `session/update` 历史回放）、`chunks`、`toolCall`、`clarify`、`permissionOptions`、`promptStopReason` 等，供 Task 5/6 共用。

- [ ] **Step 1: 写失败测试**（Task 5 部分）

```swift
func testHandshakeNewSessionEmitsSessionModelAndRunning()
  // 本地会话 options(resumeSessionID: nil, mcpServers: [ada helper…], contextPrompt: "CTX")
  // 断言 requests.log[0].method == "initialize", protocolVersion == 1, clientInfo.name == "ADA-controller"
  // requests.log[1].method == "session/new", cwd == workspace.path, mcpServers == [{name:"ada",…,env:[]}]
  // 事件序列含 .stateChanged(.running)、.sessionID("fake-session-1")、.modelChanged("fake-model")
func testHandshakeLocalSessionPassesEmptyMCPServers()
func testResumeDropsReplayedUpdatesBeforeResponse()
  // 场景 resumeReplay：resume 响应前发 user/assistant/tool_call 通知；断言没有任何 .item 事件，且用的是存储 id
func testResumeErrorFallsBackToNewSessionAndRetriesPrompt()
  // 场景 resumeError；start 后 send("hi")；断言最终 requests 含 session/resume → session/new → session/prompt，
  // 事件含 .sessionID(新 id)，且 prompt 含上下文块
func testSendPromptContextOnlyOnFirstTurnAndFocusPrefix()
  // 第一次 send("hello", focus "win-pc")：blocks == [contextPrompt, focus+text]；第二次 send("again", nil)：blocks 仅用户文本
func testSlashTextDoesNotConsumeContextPrompt() // 先 send("/model") 只发一个文本块；再 send("hi") 仍附上下文块
func testInterruptSendsCancelNotification() // 运行中 interrupt() == true 且 requests.log 含 method "session/cancel" 与 sessionId
func testSetModelAndPermissionModeSendRPCs() // set_model{"sessionId","modelId"}、set_mode{"sessionId","modeId":"accept_edits"}
func testStopIsBoundedAndEmitsStoppedOnce()
func testHandshakeTimeoutFailsCleanly() // handshakeTimeout 0.2s + 假脚本对 initialize 不回 → .failed，进程退出
func testProcessExitDuringTurnEmitsErrorResultThenStopped() // 假脚本在 prompt 中途退出
func testOversizedStdoutLineFailsSession() // 假脚本输出 > 2MiB 单行 → .failed，进程被终止
```

- [ ] **Step 2: 运行确认失败**（`-only-testing:AdaControllerCoreTests/HermesProcessServiceTests`）

- [ ] **Step 3: 实现** `ClaudeProcessEvent` 新分支 + `HermesProcessService` 基础能力（事件映射先只做文本/思考/结果，工具与权限在 Task 6 接入）

- [ ] **Step 4: 运行通过**（同时跑 `ClaudeProcessServiceTests` 确认无回归）

- [ ] **Step 5: Commit**

```bash
git add ADA-controller/Sources/AdaControllerCore/Services/HermesProcessService.swift ADA-controller/Sources/AdaControllerCore/Services/ClaudeProcessService.swift ADA-controller/Tests/AdaControllerCoreTests/HermesProcessServiceTests.swift ADA-controller/Tests/AdaControllerCoreTests/FakeHermesAgent.swift
git commit -m "feat(controller): 增加 Hermes ACP 进程服务基础能力"
```

---

### Task 6: Hermes 事件映射（流式提交、工具、结果）与权限询问

**Files:**
- Modify: `ADA-controller/Sources/AdaControllerCore/Services/HermesProcessService.swift`
- Test: `ADA-controller/Tests/AdaControllerCoreTests/HermesProcessServiceTests.swift`

**Interfaces:**
- Consumes Task 4 `HermesACPClient`、Task 5 `HermesProcessService`、`PermissionPrompting`。
- 流式提交：`agent_message_chunk`/`agent_thought_chunk` 发 `.textDelta`/`.thinkingDelta` 并累积；在 `messageId` 变化、`tool_call` 前、思考转文本、`session/prompt` 响应、进程收尾时发 `.assistantText(full)` / `.assistantThinking(full)` 并清空；空/纯空白段不提交。
- 工具：`tool_call` → `.toolUse(id: toolCallId, name: title ?? kind ?? "tool", inputJSON: 紧凑排序 rawInput 或 "{}")`；`tool_call_update` `pending/in_progress` → `.toolProgress(id:name:elapsedSeconds:)`；`completed/failed` → `.toolResult(id:output:isError:)` 每 id 仅一次（输出优先 `rawOutput`，字符串原样、对象紧凑排序 JSON，否则拼接 `content` text 块）。
- 其它 `sessionUpdate` → `.item(.event(.system(subtype: "acp_<sessionUpdate>", sessionID: nil)))`。
- prompt 响应 `stopReason`：`end_turn→"完成"`、`cancelled→"已中断"`、`refusal→"拒绝回答"`、其它原样，`.result(isError:false, summary:costUSD:nil, durationMs:本轮耗时, sessionID: hermesSessionId)`；prompt 错误 `.result(isError:true, summary: "Hermes 错误：<message>")`；进程退出仍有轮次先 `.result(isError:true, summary: "Hermes 进程已退出（退出码 x）")`。
- 权限 `session/request_permission`（agent→client 请求）：
  - 选项含 `optionId == "skip"` → 直接回 `selected skip`，不调 `prompting`。
  - `autoApprovePermissions == true` → 选 `allow_session` → kind `allow_once` → 任一 kind 前缀 `allow`；无则 `cancelled`。
  - `autoApprovePermissions == false` → 构造 `PermissionRequest(id: "acp-\(rpcID)", toolName: title ?? kind ?? "Hermes 工具", inputJSON: 紧凑排序 rawInput 或 "{}", toolUseID: toolCallId, requestedAt: now)` 调 `prompting.ask`；`allowOnce`→kind `allow_once`、`allowSession`→优先 `optionId == "allow_session"`（回退任一 allow）、`deny/超时`→优先 `optionId == "deny"` 或 kind 前缀 `reject`；无匹配回 `cancelled`。
  - 进程终止/`stop` 时对所有挂起询问调用 `prompting.cancel("acp-\(rpcID)")`。

- [ ] **Step 1: 写失败测试**（追加到 `HermesProcessServiceTests`）

```swift
func testChunksEmitDeltasAndCommitOnToolAndTurnEnd()
func testThoughtFlushesWhenTextStarts()
func testBlankChunkDoesNotProduceAssistantMessage()
func testChunkWithoutMessageIDStillCommitsOnToolAndEnd()
func testToolCallAndUpdatesMapToSingleResult() // rawInput 排序 JSON；progress 有 elapsed；completed/failed 各一次；重复 completed 不再发
func testRawOutputObjectSerializedAndContentFallback()
func testOtherUpdatesSurfaceOnlyAsRawSystemEvents() // plan/usage_update/… → .system(subtype: "acp_plan")
func testPromptStopReasonsMapToResults() // end_turn/cancelled/refusal
func testPromptRPCErrorEmitsErrorResult()
func testClarifyCardSelectsSkipInBothModes() // autoApprove true/false 都不询问、都回 selected "skip"
func testAutoApproveSelectsAllowSessionPriority()
func testManualApprovalMapsChoicesToOptionIDs() // 三种 decision；request.id == "acp-<rpcid>"
func testManualApprovalWithoutMatchingOptionReturnsCancelled()
func testStopCancelsPendingPermissionPrompt() // 阻塞 prompter + cancel 断言
```

- [ ] **Step 2: 运行确认失败**（`-only-testing:AdaControllerCoreTests/HermesProcessServiceTests`）

- [ ] **Step 3: 实现**（`FakeHermesAgent` 增加对应场景：chunks、toolCall、clarify、permissionOptions）

- [ ] **Step 4: 运行通过**

- [ ] **Step 5: Commit**

```bash
git add ADA-controller/Sources/AdaControllerCore/Services/HermesProcessService.swift ADA-controller/Tests/AdaControllerCoreTests/HermesProcessServiceTests.swift ADA-controller/Tests/AdaControllerCoreTests/FakeHermesAgent.swift
git commit -m "feat(controller): Hermes 流式事件映射与权限询问"
```

---

### Task 7: helper 配置 requireRelayApproval

**Files:**
- Modify: `ADA-controller/Sources/AdaControllerCore/MCP/MCPHelperConfig.swift`
- Modify: `ADA-controller/Sources/AdaControllerCore/Services/MCPConfigBuilder.swift`
- Test: `ADA-controller/Tests/AdaControllerCoreTests/MCPHelperConfigTests.swift`、`MCPConfigBuilderTests.swift`

**Interfaces:**
- `MCPHelperConfig` 新增 `public var requireRelayApproval: Bool`（init 默认 false；`init(from:)` `decodeIfPresent` 默认 false；`encode` 仅在 true 时写出）。
- 校验：`requireRelayApproval == true` 且 `approvalSocket == nil` → `.invalid("requireRelayApproval 为 true 时必须提供 approvalSocket（本会话审批通道），当前为空")`；`normalized` 返回值携带原值。
- `MCPConfigBuilder.helperConfig/writeHelperConfig` 末尾新增参数 `requireRelayApproval: Bool = false`，透传给 `MCPHelperConfig`。

- [ ] **Step 1: 写失败测试**

```swift
func testRequireRelayApprovalDefaultsFalseAndEncodesOnlyWhenTrue()
func testRequireRelayApprovalRequiresApprovalSocket()
func testHelperConfigWritesRequireRelayApproval()
```

- [ ] **Step 2: 运行确认失败**（`-only-testing:AdaControllerCoreTests/MCPHelperConfigTests -only-testing:AdaControllerCoreTests/MCPConfigBuilderTests`）

- [ ] **Step 3: 实现**

- [ ] **Step 4: 运行通过**

- [ ] **Step 5: Commit**

```bash
git add ADA-controller/Sources/AdaControllerCore/MCP/MCPHelperConfig.swift ADA-controller/Sources/AdaControllerCore/Services/MCPConfigBuilder.swift ADA-controller/Tests/AdaControllerCoreTests/MCPHelperConfigTests.swift ADA-controller/Tests/AdaControllerCoreTests/MCPConfigBuilderTests.swift
git commit -m "feat(controller): helper 配置支持远程工具逐次确认开关"
```

---

### Task 8: 审批通道支持 relayTool（App 侧与 helper 侧）

**Files:**
- Modify: `ADA-controller/Sources/AdaControllerCore/Services/DirectActionApproval.swift`
- Modify: `ADA-controller/Sources/AdaControllerCore/Services/DirectActionChannel.swift`
- Modify: `ADA-controller/Sources/ada-mcp/AdaMCPMain.swift`
- Test: `ADA-controller/Tests/AdaControllerCoreTests/DirectActionChannelTests.swift`、`DirectActionApprovalTests.swift`（补充）

**Interfaces:**
- `DirectActionRequest` / `ApprovedDirectAction` 新增 `public let isRelay: Bool`（默认 false）；`submit(...)`/`authorizeReadOnly(...)` 产生的请求 `isRelay == false`。
- `DirectActionApproval.submitRelay(sessionID: UUID, machineName: String, tool: String, arguments: Data, requestID: UUID = UUID()) async -> Outcome`：会话不匹配/撤回/重复 ID 规则同 `submit`；`machineName` 去空白为空直接 `.denied("机器名称为空，拒绝执行")`；不区分只读（调用方总是走 submitRelay）；内部用 `machineID: UUID()` 占位、`isRelay: true`；超时 60s 拒绝。
- `DirectActionServer.init` 末尾新增 `allowedRelayMachines: Set<String> = []`，保存之。
- `DirectActionServer.handleRequest`：若 `object["kind"] as? String == "relayTool"`：校验 `id` UUID、`machine` 非空字符串、`tool` 非空；`allowedRelayMachines.contains(machine)` 否则回 `{"id", "ok": false, "message": "机器不在本会话绑定内"}`；通过 `approval.submitRelay(sessionID:machineName:tool:arguments:requestID:)`；`.allowed` → `{"id", "ok": true, "approved": true}`；`.denied(reason)` → `{"id", "ok": false, "message": reason}`。中继请求不做同签名去重（每次调用单独审批）。
- 既有直连请求路径（含 `cancel` 行）不变。
- helper 侧新增 `public actor RelayApprovalRouter: MachineRouting`（放 `DirectActionChannel.swift`，复用 `SocketLineIO`）：`init(socketPath: String, relay: any MachineRouting)`；`call` 打开新连接发 `{"id": uuid, "kind": "relayTool", "machine": machine, "tool": tool, "arguments": argumentsObject}`，读一行；仅当 `ok == true && approved == true` 才 `await relay.call(...)`；其它情况抛 `MachineSessionError.toolError(code: -32000, message: message ?? "远程工具未获批准")`；未批准绝不调用 relay。`cancel` 在独立连接发 `{"cancel": id, "machine": machine}` 后转发 `relay.cancel`；`statuses/refresh/reapIdle/shutdown` 转发 relay。
- `AdaMCPMain`：`requireRelayApproval == true` 时（配置校验保证有 `approvalSocket`）用 `RelayApprovalRouter(socketPath: socket, relay: relayRouter)` 包装 relay 路由后再交给 `CompositeMachineRouter`。

- [ ] **Step 1: 写失败测试**

```swift
// DirectActionChannelTests
func testRelayToolRequestApprovedReturnsApprovedTrueAndDoesNotExecute() // 断言 executor 零调用、approval 请求 isRelay == true
func testRelayToolRequestDeniedReturnsError() // deny → {"ok":false,"message":"用户拒绝"}
func testRelayToolRequestForUnboundMachineRejectedWithoutApproval()
func testRelayToolRequestTimesOutAsDenied() // 注入短超时 approval
// DirectActionApprovalTests
func testSubmitRelayProducesRelayRequestAndRejectsEmptyMachine()
// AdaMCPMain/RelayApprovalRouter 测试（核心层）：直连 socket 测试里用简单 FakeRelayRouter，验证
func testRelayApprovalRouterExecutesOnlyAfterApproval()
func testRelayApprovalRouterDeniedNeverTouchesRelay()
func testRelayApprovalRouterCancelSendsCancelAndForwardsCancel()
```

- [ ] **Step 2: 运行确认失败**（`-only-testing:AdaControllerCoreTests/DirectActionChannelTests -only-testing:AdaControllerCoreTests/DirectActionApprovalTests`）

- [ ] **Step 3: 实现**

- [ ] **Step 4: 运行通过**（含既有 DirectAction* 测试无回归）

- [ ] **Step 5: Commit**

```bash
git add ADA-controller/Sources/AdaControllerCore/Services/DirectActionApproval.swift ADA-controller/Sources/AdaControllerCore/Services/DirectActionChannel.swift ADA-controller/Sources/ada-mcp/AdaMCPMain.swift ADA-controller/Tests/AdaControllerCoreTests/DirectActionChannelTests.swift ADA-controller/Tests/AdaControllerCoreTests/DirectActionApprovalTests.swift
git commit -m "feat(controller): 远程工具逐次确认审批通道与 helper 网关"
```

---

### Task 9: ChatController 双服务路由与共用准备

**Files:**
- Modify: `ADA-controller/Sources/AdaControllerUI/ChatController.swift`
- Modify: `ADA-controller/Sources/AdaControllerUI/Views/PermissionSheetView.swift`（中继审批标题/说明区分）
- Test: `ADA-controller/Tests/AdaControllerUIUnitTests/ChatControllerAgentTests.swift`（新建）

**Interfaces:**
- `ChatController` 新增只读：`public var agentKind: AgentKind { activeSession?.agentKind ?? .claude }`、`public var agentDisplayName: String`。
- 内部：`claudeService: ClaudeProcessService`、`hermesService: HermesProcessService`（均以 `coordinator`、`interruptTimeout` 初始化）；`serviceSessionToken` 与 `activeServiceKind` 配对记录。
- `begin`：
  - `model = session.agentKind == .claude ? config.model : nil`；
  - 定位按 `session.agentKind` 选 `ClaudeBinaryLocator` / `HermesBinaryLocator`，失败文案按智能体；
  - MCP 文件：绑定会话两种都写 `helper-config.json`，仅 Claude 写 `mcp-config.json`；本机会话两种都删除旧 helper 配置，仅 Claude 写空 `mcp-config.json`；
  - `requireRelayApproval = session.agentKind == .hermes && config.remoteToolsRequireApproval`，写入 helper 配置；
  - 启动 `DirectActionServer` 条件：`!sessionBinding.directIDs.isEmpty || requireRelayApproval`，`allowedRelayMachines: Set(sessionBinding.relayNames)`；
  - 启动：Claude 走原 `ClaudeArgumentsBuilder` + `claudeService.start`；Hermes 走 `HermesLaunchOptions(resumeSessionID: session.hermesSessionID, mcpServers: needsHelper ? [HermesMCPServer(name:"ada", command: helperURL.path, args:["--config", helperConfigURL.path])] : [], contextPrompt: AgentPromptBuilder.systemPrompt(agent: .hermes, boundMachines: boundMachines, hasDirectMachines: !sessionBinding.directIDs.isEmpty, customSystemPrompt: config.customSystemPrompt), autoApprovePermissions: !config.remoteToolsRequireApproval)` + `LaunchSpec(executable: hermesBinary, arguments: [], environment: environment, currentDirectory: workspaceURL)` + `hermesService.start(spec, options:onEvent:)`；
  - `.sessionID(id)` 按 `activeSession?.agentKind` 写 `claudeSessionID` 或 `hermesSessionID`；`.modelChanged(m)` 更新 `model`；
  - `send/interrupt/setModel/setPermissionMode/shutdown` 按会话智能体路由到对应服务（shutdown 用记录的 kind + token 停对应服务）；
  - 日志来源使用 `agentKind.logSource`。
- `PermissionSheetView` 的直连审批 sheet：`request.isRelay` 时标题为“确认远程操作”、说明采用“批准后只会执行这一次…”现有文案，其余不变。

- [ ] **Step 1: 写失败测试** `ChatControllerAgentTests.swift`（`@MainActor`，`@testable import AdaControllerUI`）

```swift
func testHermesLocalSessionBeginUsesFakeACPAndStoresSessionID()
  // 临时目录 + FakeHermesAgent 脚本作为 config.hermesBinaryPath；
  // ChatSession(agentKind: .hermes) + AppConfig(hermesBinaryPath: script.path, workspacePath: temp)
  // await chat.begin(session:config:token:""); waitUntil state == .running
  // 断言 chat.activeSession?.hermesSessionID == "fake-session-1"；chat.model == "fake-model"
  // 断言 requests.log 无 mcp-config，session/new 的 mcpServers == []
func testHermesSessionIDEventDoesNotOverwriteClaudeSessionID() // 模拟 agentKind .claude 会话收到 sessionID → 写 claudeSessionID
func testHermesUnboundLocalSessionHasNoHelperApproval() // requireRelayApproval 配置不出现在 helper 配置（本机不写 helper 配置文件）
```

- [ ] **Step 2: 运行确认失败**（`-only-testing:AdaControllerUIUnitTests/ChatControllerAgentTests`）

- [ ] **Step 3: 实现 ChatController 与 PermissionSheetView 路由/标题**

- [ ] **Step 4: 运行通过**（含既有 UI 单测）

- [ ] **Step 5: Commit**

```bash
git add ADA-controller/Sources/AdaControllerUI/ChatController.swift ADA-controller/Sources/AdaControllerUI/Views/PermissionSheetView.swift ADA-controller/Tests/AdaControllerUIUnitTests/ChatControllerAgentTests.swift
git commit -m "feat(controller): ChatController 按会话智能体路由 Claude 与 Hermes"
```

---

### Task 10: 新建会话选择与界面标识

**Files:**
- Modify: `ADA-controller/Sources/AdaControllerUI/AppState.swift`
- Modify: `ADA-controller/Sources/AdaControllerUI/Views/NewChatSheet.swift`
- Modify: `ADA-controller/Sources/AdaControllerUI/Views/ComposerView.swift`
- Modify: `ADA-controller/Sources/AdaControllerUI/Views/ChatView.swift`
- Modify: `ADA-controller/Sources/AdaControllerUI/Views/SidebarView.swift`
- Test: `ADA-controller/Tests/AdaControllerUIUnitTests/AppStateDiscoveryTests.swift`（补充）

**Interfaces:**
- `AppState.requestNewChat(prefill:)`：不再按 `machines.isEmpty` 分流，始终 `isNewChatPickerPresented = true`。
- `AppState.createNewChat(boundMachines: [String], directBindings: [String: UUID] = [:], agent: AgentKind = .claude)`：`ChatSession` 写入 `agentKind: agent`；日志行含智能体名。
- `NewChatSheet`：`@State private var selectedAgent: AgentKind = .claude`，`onAppear` 重置为 `appState.config.defaultAgent` 且清空主机勾选；顶部新增「智能体」GroupBox（Picker：Claude / Hermes，可访问性标识 `pick-agent-claude` / `pick-agent-hermes`）；确认按钮调用 `createNewChat(..., agent: selectedAgent)`；摘要显示“未选择主机：本机会话 · Claude”之类含智能体名；未配置机器时主机组显示现有“尚未配置被控机器，将创建本机会话。”。
- `ComposerView` / `ChatView` 中硬编码 “Claude 正在执行任务…”“正在启动 Claude…”“Claude 尚未启动。”“正在启动 Claude…” 替换为 `chat.agentDisplayName`（Claude 会话文本与原字面一致：如 `"\(chat.agentDisplayName) 正在启动…"`）。
- `SidebarView` 会话行标题旁加 `Text(session.agentKind.displayName)` 小胶囊徽章（沿用现有 `.caption2`/`.background(.quaternary, in: Capsule())` 样式）。

- [ ] **Step 1: 写失败测试**（追加到 `AppStateDiscoveryTests`）

```swift
func testRequestNewChatWithoutMachinesStillPresentsPicker()
func testCreateNewChatRecordsAgentKindAndPersists()
  // createNewChat(boundMachines: [], agent: .hermes) → activeSession?.agentKind == .hermes，转录文件解码后仍 .hermes
func testCreateNewChatDefaultsToClaude()
```

- [ ] **Step 2: 运行确认失败**（`-only-testing:AdaControllerUIUnitTests/AppStateDiscoveryTests`）

- [ ] **Step 3: 实现上述 UI/AppState 改动**

- [ ] **Step 4: 运行通过**

- [ ] **Step 5: Commit**

```bash
git add ADA-controller/Sources/AdaControllerUI/AppState.swift ADA-controller/Sources/AdaControllerUI/Views/NewChatSheet.swift ADA-controller/Sources/AdaControllerUI/Views/ComposerView.swift ADA-controller/Sources/AdaControllerUI/Views/ChatView.swift ADA-controller/Sources/AdaControllerUI/Views/SidebarView.swift ADA-controller/Tests/AdaControllerUIUnitTests/AppStateDiscoveryTests.swift
git commit -m "feat(controller): 新建会话可选择 Claude 或 Hermes 并在界面标识"
```

---

### Task 11: 设置页默认智能体与 Hermes CLI

**Files:**
- Modify: `ADA-controller/Sources/AdaControllerUI/Settings/SettingsView.swift`（`SettingsDraft`）
- Modify: `ADA-controller/Sources/AdaControllerUI/Settings/AgentSettingsTab.swift`
- Test: `ADA-controller/Tests/AdaControllerUIUnitTests/AppStateDiscoveryTests.swift`（补充）

**Interfaces:**
- `SettingsDraft` 新增 `var defaultAgent: AgentKind`、`var hermesBinaryPath: String`：`init` 取 `config.defaultAgent` / `config.hermesBinaryPath ?? ""`；`makeConfig(preserving:)` 仅在变化时覆盖（binary 去空白空串→nil）；`commitAfterSave` 回填。
- `AgentSettingsTab`：新增「默认智能体」GroupBox（Picker 绑定 `$draft.defaultAgent`，说明只影响新建会话初始选择）；新增「Hermes CLI」GroupBox（TextField 路径 + 「自动检测」按钮：`Task { let url = await HermesBinaryLocator().locate(explicitPath: nil); if let url { draft.hermesBinaryPath = url.path; versionText = await HermesBinaryLocator().version(at: url) ?? "未获取到版本" } else { versionText = "未找到 hermes-acp" } }` + 版本/未找到文案）；既有「后台智能体」组标题改为「Claude 自定义 agent」。

- [ ] **Step 1: 写失败测试**

```swift
func testSettingsDraftRoundTripsDefaultAgentAndHermesPath()
func testSettingsDraftOnlyWritesChangedAgentFields() // 未编辑时不覆盖外部改动；编辑后写入与清空
```

- [ ] **Step 2: 运行确认失败**（`-only-testing:AdaControllerUIUnitTests/AppStateDiscoveryTests`）

- [ ] **Step 3: 实现**

- [ ] **Step 4: 运行通过**

- [ ] **Step 5: Commit**

```bash
git add ADA-controller/Sources/AdaControllerUI/Settings/SettingsView.swift ADA-controller/Sources/AdaControllerUI/Settings/AgentSettingsTab.swift ADA-controller/Tests/AdaControllerUIUnitTests/AppStateDiscoveryTests.swift
git commit -m "feat(controller): 设置支持默认智能体与 Hermes CLI 路径"
```

---

### Task 12: 文档、全量验证与收尾

**Files:**
- Modify: `ADA-controller/README.md`
- Test: 全量 Core / UI 单元测试 + 应用构建

- [ ] **Step 1: 更新 ADA-controller/README.md**：说明新建会话可选择 Claude / Hermes、Hermes 经 `hermes-acp`（ACP，需本机 Hermes Agent 安装，可设置路径/自动检测）、Hermes 会话同样支持绑定被控机器/直连审批/远程工具逐次确认、设置项说明、目录结构新增文件。

- [ ] **Step 2: 全量核心与 UI 单测**

Run: `cd ADA-controller && xcodegen generate && xcodebuild -project ADA-controller.xcodeproj -scheme AdaControllerApp -derivedDataPath ../build/ada-controller test -only-testing:AdaControllerCoreTests -only-testing:AdaControllerUIUnitTests`
Expected: 全部 PASS（0 failures）。

- [ ] **Step 3: 构建 App 与 helper（含签名校验）**

Run: `cd ADA-controller && ./scripts/build.sh`
Expected: `built: .../ADA-controller.app` 且 `codesign --verify` 通过（含 `Contents/Helpers/ada-mcp`）。

- [ ] **Step 4: Commit**

```bash
git add ADA-controller/README.md
git commit -m "docs(controller): 说明 Claude/Hermes 双智能体会话"
```
