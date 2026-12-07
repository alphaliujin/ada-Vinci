# ADA-controller Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build ADA-controller, a native macOS 14+ SwiftUI control app that connects to ada-relay, monitors controlled machines, and embeds the Claude Code CLI as a long-lived stream-json child process with remote-control MCP tools and native permission prompts.

**Architecture:** One app bundle with three layers (App / UI / Core) plus an embedded `ada-mcp` helper executable. The app keeps its own relay client connection for monitoring; `claude` spawns the helper, which keeps a second relay client connection for remote tool calls. Permission prompts and turn control travel over the CLI's stdio control protocol (`--permission-prompt-tool stdio`), rendered as native sheets. Relay protocol code is reused from the in-repo AdaCore package; client-side routing is adapted from `local/Sources/AdaLocalCore`.

**Tech Stack:** Swift 5 language mode, SwiftUI + AppKit + Foundation + Security, XcodeGen 2.45.x, xcodebuild, in-repo Swift package AdaCore (AdaProtocol/AdaTransport/AdaClient), no third-party runtime dependencies.

**Spec:** `docs/superpowers/specs/2026-12-06-ada-controller-design.md`

## Global Constraints

- Deployment target macOS 14.0; release builds universal (arm64 + x86_64); Apple frameworks only.
- No Electron/Flutter, no paid SDKs, no third-party runtime packages. Build-time XcodeGen is allowed (repo convention).
- Never write tokens or environment secrets to config.json, logs, UI, or mcp.json. Tokens live in Keychain; env values live in Keychain; logs mask any run of 32+ credential-like characters.
- All process launching and shell use is wrapped: `ProcessRunner` for short-lived commands, a guarded actor for the long-lived `claude` process. No `try!`, no force-unwrapping external data, no unhandled `fatalError` on I/O.
- Remote MCP tools are auto-approved by default; local built-in tools go through the native permission sheet (unless the user picked bypass). Inheriting user Claude settings is default and must be disclosed in UI/README.
- Every permission path fails closed: timeout, crash, EOF, or unknown control request → deny.
- Code comments in Chinese, detailed at module/type/non-obvious-logic level; identifiers in English. UI copy in Chinese, standard macOS controls/materials.
- Repo root is `/Users/alpha/codespace/ada-vinci`; all new app code lives under `ADA-controller/`. Do not modify AdaLocal, AdaCore, relay, agent, or protocol.md.
- Commit steps below are part of the standard TDD loop, but **do not commit unless the user has explicitly authorized commits** for this work; otherwise run the diff-review step and defer committing to the final confirmation.

## Review Focus

Inputs/conditions the spec implies but no single feature test fully covers — each needs a test in the owning task:

1. **Noisy/large child output** (claude stdout lines > 1 MB, multi-MB tool results, stderr floods): line reader must buffer safely, UI must truncate display, stderr must drain concurrently (Task 12, Task 14).
2. **Unknown or malformed CLI events/control requests** from a newer CLI: ignore/log, never crash; unknown permission requests fail closed (Task 9, Task 11).
3. **Process death mid-turn** (claude exits, helper crashes, relay drops during a tool call): state machine settles, pending permission resolves deny, UI offers resume, no hung spinner (Task 12, Task 14).
4. **Concurrent permission prompts / user ignores sheet**: prompts serialize, timeout denies, session-always-allow works (Task 11, Task 15).
5. **Missing or broken credentials / CLI / login**: first-run and failure states give actionable UI, no crash (Task 4, Task 12, Task 15).

---

### Task 1: Project skeleton, XcodeGen, icon, build script

**Files:**
- Create: `ADA-controller/project.yml`
- Create: `ADA-controller/Sources/AdaControllerApp/AdaControllerApp.swift`
- Create: `ADA-controller/Sources/AdaControllerApp/Info.plist`
- Create: `ADA-controller/Sources/AdaControllerApp/Assets.xcassets/Contents.json`
- Create: `ADA-controller/Sources/AdaControllerApp/Assets.xcassets/AccentColor.colorset/Contents.json`
- Create: `ADA-controller/Sources/AdaControllerApp/Assets.xcassets/AppIcon.appiconset/Contents.json`
- Create: `ADA-controller/Sources/AdaControllerUI/MainWindowView.swift` (placeholder)
- Create: `ADA-controller/Sources/AdaControllerCore/Version.swift`
- Create: `ADA-controller/Sources/ada-mcp/AdaMCPMain.swift` (stub printing version to stderr)
- Create: `ADA-controller/scripts/make-icon.swift`
- Create: `ADA-controller/scripts/build.sh`
- Create: `ADA-controller/.gitignore`
- Create: `ADA-controller/README.md` (skeleton, filled in Task 16)

**Interfaces:**
- Produces: target names `AdaControllerApp`, `AdaControllerUI`, `AdaControllerCore`, `ada-mcp`, `AdaControllerCoreTests`; helper path contract `Contents/Helpers/ada-mcp`; `AdaControllerVersion.value == "0.1.0"`.
- Produces: build command contract used by every later task:
  `cd ADA-controller && xcodegen generate && xcodebuild -project ADA-controller.xcodeproj -scheme AdaControllerApp -configuration Debug -derivedDataPath ../build/ada-controller test`

- [ ] **Step 1: Write project.yml**

Mirror `local/project.yml`: `name: ADA-controller`, `options.bundleIdPrefix: com.ada-vinci`, deployment target macOS 14.0, package `AdaCore` at `../AdaCore`, base settings `SWIFT_VERSION: "5.0"`, `CODE_SIGN_STYLE: Manual`, `CODE_SIGN_IDENTITY: "-"`.

Targets: `AdaControllerCore` (library.static, deps AdaClient/AdaProtocol/AdaTransport), `AdaControllerUI` (library.static, dep Core), `ada-mcp` (`type: tool`, dep Core + AdaCore), `AdaControllerApp` (application, `productName: ADA-controller`, deps UI/Core/AdaCore, `INFOPLIST_FILE`, `GENERATE_INFOPLIST_FILE: NO`, `ENABLE_APP_SANDBOX: NO`, `ENABLE_HARDENED_RUNTIME: NO`; dependency on `ada-mcp` with `embed: true`, `codeSign: true`, `link: false`, `copy: {destination: wrapper, subpath: Contents/Helpers}`), `AdaControllerCoreTests` (unit test bundle, deps Core + AdaCore, `GENERATE_INFOPLIST_FILE: YES`). Scheme `AdaControllerApp` builds app + tests, test target `AdaControllerCoreTests`.

If XcodeGen's tool copy destination misbehaves, use a `postBuildScripts` entry on the app that runs `ditto "$BUILT_PRODUCTS_DIR/ada-mcp" "$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers/ada-mcp"`; the verification below decides.

- [ ] **Step 2: Add placeholders and Info.plist**

`AdaControllerApp.swift`: `@main struct AdaControllerApp: App { var body: some Scene { WindowGroup { MainWindowView() } } }`. Placeholder `MainWindowView` shows a `Text` for now. Info.plist mirrors `local/Sources/AdaLocalApp/Info.plist` but: `CFBundleDisplayName` / `CFBundleName` = `ADA-controller`, `CFBundleIdentifier` = `$(PRODUCT_BUNDLE_IDENTIFIER)`, `CFBundleShortVersionString` = `0.1.0`, `LSMinimumSystemVersion` = `14.0`, `LSUIElement` = false (omit), `LSApplicationCategoryType` = `public.app-category.developer-tools`, `NSHighResolutionCapable` true, `CFBundleDevelopmentRegion` `zh_CN`.

Assets: empty AppIcon.appiconset with a standard Contents.json (no images yet), AccentColor.colorset with a system-blue-ish sRGB color. `AdaControllerVersion.value = "0.1.0"`.

- [ ] **Step 3: Add icon generator and build script**

`make-icon.swift`: AppKit/CoreGraphics script rendering a 1024×1024 rounded-square gradient (graphite → blue) with a white node/terminal glyph; writes 16,32,64,128,256,512,1024 PNGs plus `Contents.json` into `AppIcon.appiconset`. Run with `swift scripts/make-icon.swift` from `ADA-controller/`. `build.sh` runs `xcodegen generate` then the debug xcodebuild command above and `codesign --verify --deep --strict` on the product.

- [ ] **Step 4: Generate and build**

Run: `cd ADA-controller && swift scripts/make-icon.swift && xcodegen generate && xcodebuild -project ADA-controller.xcodeproj -scheme AdaControllerApp -configuration Debug -derivedDataPath ../build/ada-controller build`
Expected: `BUILD SUCCEEDED`; `../build/ada-controller/Build/Products/Debug/ADA-controller.app/Contents/Helpers/ada-mcp` exists and is executable; `codesign --verify --deep --strict` passes.

- [ ] **Step 5: Review diff (commit only if authorized)**

Run `git status` and `git diff -- ADA-controller`; verify no build products, no credentials, no `.DS_Store`. Commit message if authorized: `feat(controller): 工程骨架与构建脚本`.

---

### Task 2: App paths, config model, config store

**Files:**
- Create: `ADA-controller/Sources/AdaControllerCore/Utilities/AppPaths.swift`
- Create: `ADA-controller/Sources/AdaControllerCore/Models/AppConfig.swift`
- Create: `ADA-controller/Sources/AdaControllerCore/Services/ConfigStore.swift`
- Test: `ADA-controller/Tests/AdaControllerCoreTests/ConfigStoreTests.swift`
- Test: `ADA-controller/Tests/AdaControllerCoreTests/Support.swift` (temp-dir helper + env override helper)

**Interfaces:**
- Produces: `AppPaths.supportDirectory/configURL/sessionsDirectory/workspaceURL/mcpDirectory/ensureDirectories()`; support dir honors env `ADA_CONTROLLER_SUPPORT` (used by tests and manual runs).
- Produces: `AppConfig` with fields from spec §6.2 plus `inheritUserSettings: Bool` defaults `true`, `remoteToolsRequireApproval: Bool` defaults `false`, `workspacePath: String?`; `PermissionMode` enum `ask|acceptEdits|bypass`.
- Produces: `ConfigStore(url:)`, `load() throws -> AppConfig`, `loadOrDefault() throws -> AppConfig`, `save(_:) throws`, `static validate(_:) throws`; `ConfigError.missing(URL)/.io(String)/.invalid(String)`.

- [ ] **Step 1: Write failing tests** in `ConfigStoreTests.swift`:

```swift
func testMissingConfigSurfacesMissingAndLoadOrDefaultReturnsDefault() throws
func testSaveLoadRoundTripAnd0600Permissions() throws
func testPartialJSONUsesDefaults() throws   // {"relayURL":"wss://relay.example"} decodes all other defaults
func testInvalidRelayURLRejected() throws   // "ftp://x" / empty host -> .invalid
func testDuplicateOrEmptyMachinesRejected() throws
func testInvalidEffortRejected() throws     // "turbo" -> .invalid
```

`Support.swift` provides `func makeTempDir() throws -> URL` and `func withSupportOverride(_ url: URL, _ body: () throws -> Void) rethrows` (sets/restores `ADA_CONTROLLER_SUPPORT`).

- [ ] **Step 2: Run tests to verify they fail**

Run: `xcodebuild ... test -only-testing:AdaControllerCoreTests/ConfigStoreTests`
Expected: compile failure (types missing) or failing tests.

- [ ] **Step 3: Implement**

`AppConfig` uses a custom `init(from:)` with `decodeIfPresent` so older/partial JSON gets defaults. `ConfigStore.save` creates the parent with `0o700`, writes atomically, then sets `0o600`; `load` checks file mode is not group/world accessible and throws `.invalid` with a `chmod 600` hint. Validation: scheme in `http/https/ws/wss` + non-empty host; machines trimmed, non-empty, unique; effort in `low|medium|high|xhigh|max` when set; `workspacePath` non-empty when set. Error messages Chinese.

- [ ] **Step 4: Run tests to verify pass**

Expected: all `ConfigStoreTests` pass.

- [ ] **Step 5: Review diff (commit only if authorized)**

Commit if authorized: `feat(controller): 配置模型与 0600 配置存储`.

---

### Task 3: Secret store, environment secrets, masking primitive

**Files:**
- Create: `ADA-controller/Sources/AdaControllerCore/Services/SecretStore.swift`
- Create: `ADA-controller/Sources/AdaControllerCore/Utilities/SecretMasker.swift`
- Test: `ADA-controller/Tests/AdaControllerCoreTests/SecretStoreTests.swift`

**Interfaces:**
- Produces: `protocol SecretStoring: Sendable { func set(_ value: String?, account: String) throws; func get(account: String) throws -> String? }`; `KeychainSecretStore` (service `com.ada-vinci.ADA-controller`); `InMemorySecretStore`; `SecretAccounts.clientToken`/`.claudeEnvironment`; `EnvironmentSecrets.encode/decode(_:) throws -> [String:String]`.
- Produces: `SecretMasker.mask(_ text: String) -> String` replacing any run matching `[A-Za-z0-9+/=_-]{32,}` with `<已掩码>` and any `Bearer <token>` with `Bearer <已掩码>`.

- [ ] **Step 1: Write failing tests**

```swift
func testInMemoryStoreSetGetDelete()
func testEnvironmentSecretsRoundTrip()          // {"ANTHROPIC_AUTH_TOKEN":"x"} round-trips
func testMaskerMasksLongTokensButLeavesNormalText()  // host names, Chinese text untouched
func testMaskerMasksBearerHeader()
```

- [ ] **Step 2: Run to verify failure** (targeted test command).

- [ ] **Step 3: Implement**

Keychain via Security framework: `SecItemCopyMatching`, `SecItemAdd`, `SecItemUpdate`, `SecItemDelete`; `kSecAttrAccessibleAfterFirstUnlock`; nil deletes. `EnvironmentSecrets` encodes with `JSONEncoder` (sorted keys). Masker uses `NSRegularExpression` with the 32+ run rule and a Bearer rule.

- [ ] **Step 4: Run to verify pass.**

- [ ] **Step 5: Review diff (commit only if authorized).**

---

### Task 4: Import from existing ada Vinci configs

**Files:**
- Create: `ADA-controller/Sources/AdaControllerCore/Services/ConfigImporter.swift`
- Test: `ADA-controller/Tests/AdaControllerCoreTests/ConfigImporterTests.swift`

**Interfaces:**
- Produces: `ImportedConfig { relayURL: String?, machines: [String], clientToken: String? }`.
- Produces: `ConfigImporter.fromAdaLocal(url:) throws -> ImportedConfig` (reads `relayURL`, `machines`, `clientToken`); `ConfigImporter.fromCredentials(url:) throws -> ImportedConfig` (parses `key: value` lines, takes `client_token`, ignores `admin_token` and machine tokens and unkeyed lines).

- [ ] **Step 1: Write failing tests** with temp fixtures:

```swift
func testImportAdaLocalConfig()
func testImportCredentialsFileIgnoresAdminAndMachineTokens()
func testImportMissingFileThrowsActionableError()
```

- [ ] **Step 2: Run to verify failure.**

- [ ] **Step 3: Implement** with `JSONSerialization` for AdaLocal config and line parsing for credentials; trim whitespace; return `.invalid` for malformed JSON.

- [ ] **Step 4: Run to verify pass.**

- [ ] **Step 5: Review diff (commit only if authorized).**

---

### Task 5: Relay client core + monitor service

**Files:**
- Create (adapted copies from `local/Sources/AdaLocalCore/`): `RelayConnection.swift`, `MachineSession.swift`, `MachineRouter.swift`, `LocalNetwork.swift` under `ADA-controller/Sources/AdaControllerCore/Services/`
- Create: `ADA-controller/Sources/AdaControllerCore/Models/MonitorModels.swift`
- Create: `ADA-controller/Sources/AdaControllerCore/Services/RelayMonitorService.swift`
- Test: `ADA-controller/Tests/AdaControllerCoreTests/RelayMonitorServiceTests.swift`

**Interfaces:**
- Produces: copied types `OnlineState`, `MachineStatus(name,state,channels)`, `RelayState`, `RelayStatus(state,lastError)` (keep them in their copied files: `MachineRouter.swift` and `RelayConnection.swift`; do not redefine them in `MonitorModels.swift`).
- Produces: `MonitorModels.swift` defines only `MonitorSnapshot(relay, machines, bytesIn, bytesOut, updatedAt)`; freshness comes from `updatedAt`.
- Produces: `RelayMonitorService.Configuration(relayURL: URL, token: String, machines: [String])`.
- Produces: `RelayMonitorService(configuration:relay:router:refreshInterval:)`, `start() async`, `stop() async`, `refreshNow() async`, `snapshots() -> AsyncStream<MonitorSnapshot>`.
- Consumes: `RelayControlling`/`MachineRouting` protocols from the copied files; injectable in tests.

- [ ] **Step 1: Copy and adapt files, then write failing monitor tests**

Copy the four AdaLocal files unchanged except module/import headers; `RelayConnection` already accepts a `dialer`, so when constructing the default connection wrap `WSTransport` in `CountingTransport` with a `TrafficStats` actor (AdaTransport) and store `stats` in the service. Tests use fakes:

```swift
func testSnapshotContainsRelayStateMachinesAndTraffic()
func testPeriodicRefreshCallsRouterAndEmitsNewSnapshots()  // interval 20ms, expect >=2 snapshots
func testStopFinishesSnapshotStreamAndStopsRelay()
func testRefreshNowPropagates()
```

Fakes: `FakeRelay: RelayControlling` returning `.connected`, `FakeRouter: MachineRouting` with a refresh counter and configurable statuses. AsyncStream consumption must have a timeout helper (`withTimeout` in Support.swift) so a broken stream fails instead of hanging.

- [ ] **Step 2: Run to verify failure.**

- [ ] **Step 3: Implement `RelayMonitorService`**

Start `relay.run()` in a task; emit an immediate snapshot; loop with `Task.sleep(for: refreshInterval)` calling `router.refresh(machines:)` only when relay state is `.connected`, then `reapIdle()`, then emit. `stop()` cancels tasks, finishes the stream, stops router then relay. On relay state change, emit immediately (poll each loop; keep simple). Snapshot traffic from `TrafficStats.snapshot()`.

- [ ] **Step 4: Run tests to verify pass; also run `xcodebuild build` to prove copies compile.**

- [ ] **Step 5: Review diff (commit only if authorized).**

---

### Task 6: MCP server and tool catalog

**Files:**
- Create (adapted copy): `ADA-controller/Sources/AdaControllerCore/MCP/ToolCatalog.swift`, `MCPServer.swift` (from `local/Sources/AdaLocalCore/ToolCatalog.swift`, `LocalMCPServer.swift`; rename `LocalMCPServer` → `MCPServer`)
- Test: `ADA-controller/Tests/AdaControllerCoreTests/MCPServerTests.swift`

**Interfaces:**
- Produces: `ToolCatalog.tools` (10 tools, `machine` required); `MCPServer(router: MachineRouting, write: @Sendable (Data) async throws -> Void)` with `run(readLine: @Sendable () async throws -> Data?) async`.
- Consumes: `MachineRouting` from Task 5.

- [ ] **Step 1: Copy files; write failing tests**

Reuse AdaLocal's test patterns with a `FakeRouter` actor. Tests:

```swift
func testInitializeReturnsProtocolAndServerInfo()
func testToolsListHasTenToolsAndMachineRequired()
func testToolsCallStripsMachineAndRoutesToRouter()
func testToolsCallWithoutMachineReturnsMinus32602()
func testUnknownMethodReturnsMinus32601()
func testMalformedJSONLineReturnsParseError()
```

Drive the server with a scripted `readLine` queue and capture written lines; end with `nil` and `await server.run` completion.

- [ ] **Step 2: Run to verify failure.**
- [ ] **Step 3: Copy implement** (keep the existing concurrency, queue, cancellation semantics; update `serverInfo.name` to `ada` and version `0.1.0`).
- [ ] **Step 4: Run to verify pass.**
- [ ] **Step 5: Review diff (commit only if authorized).**

---

### Task 7: ada-mcp helper executable

**Files:**
- Create: `ADA-controller/Sources/AdaControllerCore/MCP/MCPHelperConfig.swift`
- Replace stub: `ADA-controller/Sources/ada-mcp/AdaMCPMain.swift`
- Test: `ADA-controller/Tests/AdaControllerCoreTests/MCPHelperConfigTests.swift`

**Interfaces:**
- Produces: `MCPHelperConfig { relayURL: String, clientToken: String, machines: [String] }` Codable + `static load(from:) throws`; validation errors Chinese.
- Helper CLI contract: `ada-mcp --config <path>`; stdout is NDJSON only; logs/errors go to stderr; exit 2 on bad config.

- [ ] **Step 1: Write failing config tests**

```swift
func testHelperConfigRoundTrip()
func testMissingTokenRejected()
func testMissingConfigArgumentIsError()  // config type validation only
```

- [ ] **Step 2: Run to verify failure.**

- [ ] **Step 3: Implement helper**

`@main` async: parse args, load config, build `RelayConnection` (with client token), `MachineRouter`, `MCPServer` writing to `FileHandle.standardOutput`; read stdin lines with `FileHandle.standardInput` into a line buffer; run server; on EOF stop router/relay and exit 0. Wrap all top-level work in do/catch → stderr + exit 1; never print to stdout outside NDJSON.

- [ ] **Step 4: Run tests + build; manually run `printf '{"jsonrpc":"2.0","id":1,"method":"tools/list"}\n' | <helper> --config <missing>` and confirm error goes to stderr, exit 2.**

- [ ] **Step 5: Review diff (commit only if authorized).**

---

### Task 8: MCP config files, launch arguments, user turn encoding, environment

**Files:**
- Create: `ADA-controller/Sources/AdaControllerCore/Services/MCPConfigBuilder.swift`
- Create: `ADA-controller/Sources/AdaControllerCore/Services/ClaudeArgumentsBuilder.swift`
- Create: `ADA-controller/Sources/AdaControllerCore/Services/UserTurnEncoder.swift`
- Create: `ADA-controller/Sources/AdaControllerCore/Utilities/ClaudeEnvironment.swift`
- Test: `MCPConfigBuilderTests.swift`, `ClaudeArgumentsBuilderTests.swift`, `UserTurnEncoderTests.swift`, `ClaudeEnvironmentTests.swift`

**Interfaces:**
- Produces: `MCPConfigBuilder.mcpConfig(helperPath:helperConfigPath:) throws -> Data`, `.writeMCPConfig(to:...)`, `.helperConfig(relayURL:clientToken:machines:) throws -> Data`, `.writeHelperConfig(to:...)` (0600).
- Produces: `ClaudeLaunchOptions` fields per spec; `ClaudeArgumentsBuilder.remoteToolNames` (10), `.arguments(for:) -> [String]`, `.systemPrompt(for:) -> String`.
- Produces: `UserTurnEncoder.line(text:focusMachine:) throws -> Data` (NDJSON).
- Produces: `ClaudeEnvironment.sanitized(_:) -> [String:String]` dropping keys equal to `CLAUDECODE` or prefixed `CLAUDE_CODE_`.

- [ ] **Step 1: Write failing tests**

MCP config: parsed JSON has `mcpServers.ada.command == helperPath`, `args == ["--config", helperConfigPath]`; helper config contains token (and file mode 0600).

Arguments (assert full array for `ask`):

```swift
let args = ClaudeArgumentsBuilder.arguments(for: .askExample)
// -p, --input-format stream-json, --output-format stream-json, --verbose,
// --include-partial-messages, --mcp-config <p>, --strict-mcp-config,
// --append-system-prompt <prompt>, --permission-mode manual,
// --permission-prompts host, --permission-prompt-tool stdio,
// --allowedTools, mcp__ada__exec ... (10 tools),
// --model opus, --effort high, --session-id <uuid>
```

Also: bypass omits `--permission-prompt-tool`; `remoteToolsRequireApproval` omits `--allowedTools`; `inheritUserSettings == false` adds `--setting-sources project`; `resumeID` wins over `sessionID`; empty model/effort omitted; system prompt lists machines and custom prompt.

User turn: decoded line equals
`{"type":"user","message":{"role":"user","content":[{"type":"text","text":"列出进程"}]},"parent_tool_use_id":null}`
and with focus machine the text begins `[控制端上下文] 当前关注机器：win-pc\n\n`.

Environment: `CLAUDECODE=1`, `CLAUDE_CODE_SESSION_ID=x`, `PATH=/bin` → only PATH survives; app-provided env overrides.

- [ ] **Step 2: Run to verify failure.**
- [ ] **Step 3: Implement** exact values from spec §6.5.
- [ ] **Step 4: Run to verify pass.**
- [ ] **Step 5: Review diff (commit only if authorized).**

---

### Task 9: Claude stream-json decoder

**Files:**
- Create: `ADA-controller/Sources/AdaControllerCore/Models/ClaudeEvent.swift`
- Create: `ADA-controller/Sources/AdaControllerCore/Services/ClaudeStreamDecoder.swift`
- Test: `ADA-controller/Tests/AdaControllerCoreTests/ClaudeStreamDecoderTests.swift`

**Interfaces:**
- Produces: `ClaudeEvent`, `ControlRequest`, `PermissionRequest`, `ClaudeStreamItem` per design; `ClaudeStreamDecoder.decode(_ line: Data) -> [ClaudeStreamItem]` (one line can yield multiple events, e.g. assistant text + tool_use).

Exact cases to parse (fixtures copied from the research report):

- `system/init` → `.event(.system(subtype:"init", sessionID:))`
- `assistant` content arrays: `text` → `.assistantText`, `thinking` → `.assistantThinking`, `tool_use` → `.toolUse(id,name,inputJSON)` (compact JSON)
- `user` content `tool_result` (string or block array) → `.toolResult(id, output, isError)`
- `stream_event` `content_block_delta` `text_delta`/`thinking_delta` → `.textDelta`/`.thinkingDelta`
- `tool_progress` → `.toolProgress(id,name,elapsedSeconds)` (round Double)
- `result` → `.result(isError, summary, costUSD, durationMs, sessionID)`
- `system/permission_denied` → `.event(.permissionDenied(toolName, toolUseID))`
- `control_request` `can_use_tool` → `.permissionRequest(requestID, PermissionRequest(toolName,inputJSON,toolUseID))`
- other `control_request` → `.controlRequest(ControlRequest(requestID, subtype, requestJSON))`
- `control_response` → `.controlResponse(requestID, responseJSON)`
- malformed JSON → `.invalid(prefix)`; unknown type → `.unknown(type)`

- [ ] **Step 1: Write failing tests** for each case above, plus a line > 1 MB containing a single large text block (assert no crash and text length preserved) and an unknown `type` (assert `.unknown`, not crash).
- [ ] **Step 2: Run to verify failure.**
- [ ] **Step 3: Implement** with `JSONSerialization`; all lookups optional; never force-cast.
- [ ] **Step 4: Run to verify pass.**
- [ ] **Step 5: Review diff (commit only if authorized).**

---

### Task 10: Chat event reducer

**Files:**
- Create: `ADA-controller/Sources/AdaControllerCore/Models/ChatModels.swift`
- Create: `ADA-controller/Sources/AdaControllerCore/Services/ChatEventReducer.swift`
- Test: `ADA-controller/Tests/AdaControllerCoreTests/ChatEventReducerTests.swift`

**Interfaces:**
- Produces: `ChatMessage`, `ChatSession`, `ClaudeResultSummary`; `ChatEventReducer` with `messages`, `streamingText`, `streamingThinking`, `toolProgress: [String:Int]`, `lastResult`, `mutating func apply(_ event: ClaudeEvent, now: Date = Date())`.

Rules (tested):

```swift
func testTextDeltasAccumulateThenCompleteMessageReplacesStreaming()
func testThinkingAndToolUseBecomeSeparateMessages()
func testToolResultAppendedWithMatchingID()
func testToolProgressUpdatesDictionaryOnly()
func testPermissionDeniedBecomesSystemMessage()
func testResultClearsStreamingAndStoresSummary()
func testMessageOrderPreserved()
```

- [ ] **Step 1: Write failing tests.**
- [ ] **Step 2: Run to verify failure.**
- [ ] **Step 3: Implement** reducer; `ChatMessage.Kind` Codable/Equatable with associated values; timestamps injected.
- [ ] **Step 4: Run to verify pass.**
- [ ] **Step 5: Review diff (commit only if authorized).**

---

### Task 11: Permission coordinator and control channel

**Files:**
- Create: `ADA-controller/Sources/AdaControllerCore/Services/PermissionCoordinator.swift`
- Create: `ADA-controller/Sources/AdaControllerCore/Services/ControlChannel.swift`
- Test: `PermissionCoordinatorTests.swift`, `ControlChannelTests.swift`

**Interfaces:**
- Produces: `PermissionPrompting` protocol (`ask(_:) async -> PermissionDecision`, `cancel(_:) async`); `PermissionPromptChoice { allowOnce, allowSession, deny }`; `PermissionCoordinator(timeout:)` actor with `ask`, `resolve(requestID:choice:) -> Bool`, `pending()`, `updates() -> AsyncStream<PermissionRequest?>`, `resetSessionRules()`, `cancelAll()`.
- Produces: `ControlChannel(write:requestTimeout:)` actor with `handle(_ item: ClaudeStreamItem)`, `handleControlResponse(requestID:responseJSON:) -> Bool`, `interrupt() async -> Bool`, `setModel(_:) async -> Bool`, `setPermissionMode(_:) async -> Bool`.

- [ ] **Step 1: Write failing coordinator tests**

```swift
func testAskPublishesPendingAndAllowOnceResolves()
func testAllowSessionAutoResolvesSameToolWithoutPublishing()
func testDenyReturnsDenyMessage()
func testTimeoutDeniesAndClearsPending()          // timeout 30ms
func testSecondAskWaitsForFirstAndIsSerialized()  // updates sequence A then B
```

- [ ] **Step 2: Write failing control channel tests** with a `RecordingWriter` (actor collecting Data lines) and a `FakePrompter` returning decisions:

```swift
func testCanUseToolAllowWritesControlResponse()     // exact JSON: behavior allow
func testCanUseToolDenyWritesMessage()
func testUnknownControlRequestGetsErrorResponseNotCrash()
func testInterruptSendsControlRequestAndResolvesOnResponse()
func testModelAndPermissionModeRequestsRoundTrip()
func testInterruptTimeoutReturnsFalse()
```

- [ ] **Step 3: Run to verify failures.**
- [ ] **Step 4: Implement.** Permission response JSON exactly:

```json
{"type":"control_response","response":{"subtype":"success","request_id":"<id>","response":{"behavior":"allow"}}}
{"type":"control_response","response":{"subtype":"success","request_id":"<id>","response":{"behavior":"deny","message":"用户拒绝"}}}
```

App-initiated request JSON exactly:

```json
{"type":"control_request","request_id":"<uuid>","request":{"subtype":"interrupt"}}
```

Serialization: one in-flight permission prompt; queue the rest; fail closed on timeout/cancel; unknown subtype → control_response error.

- [ ] **Step 5: Run to verify pass; review diff (commit only if authorized).**

---

### Task 12: Binary locator, process runner, Claude process service

**Files:**
- Create: `ADA-controller/Sources/AdaControllerCore/Services/ClaudeBinaryLocator.swift`
- Create: `ADA-controller/Sources/AdaControllerCore/Utilities/ProcessRunner.swift`
- Create: `ADA-controller/Sources/AdaControllerCore/Utilities/JSONLineCodec.swift`
- Create: `ADA-controller/Sources/AdaControllerCore/Services/ClaudeProcessService.swift`
- Test: `ClaudeBinaryLocatorTests.swift`, `ProcessRunnerTests.swift`, `ClaudeProcessServiceTests.swift`

**Interfaces:**
- Produces: `ClaudeBinaryLocator(candidates:versionProbe:)` with `locate(explicitPath: String?) async -> URL?` and `version(at:) async -> String?` (runs `claude --version` through ProcessRunner, 5s timeout); search order per spec §6.4: explicit → PATH → common paths (`~/.local/bin/claude`, `/opt/homebrew/bin/claude`, `/usr/local/bin/claude`, `~/.claude/local/claude`) → `zsh -lc 'command -v claude'`.
- Produces: `ProcessResult(exitCode, stdout, stderr)`, `ProcessRunner.run(executable:arguments:environment:currentDirectory:timeout:stdin:) async throws -> ProcessResult`; errors `.launchFailed/.timedOut/.nonZeroExit`.
- Produces: `LineSplitter` (`mutating func append(_ chunk: Data) -> [Data]`), `JSONLineCodec` helpers.
- Produces: `LaunchSpec { executable: URL, arguments: [String], environment: [String:String], currentDirectory: URL }`; `ClaudeProcessState { idle, starting, running, stopped(exitCode: Int32?), failed(String) }`; `ClaudeProcessEvent { stateChanged, item(ClaudeStreamItem), stderrLine, sessionID }`; `ClaudeProcessService(prompting:interruptTimeout:)` actor with `start(_:onEvent:)`, `send(text:focusMachine:)`, `interrupt()`, `setModel(_:)`, `setPermissionMode(_:)`, `stop()`, `state`.

- [ ] **Step 1: Write failing locator and ProcessRunner tests**

```swift
func testExplicitPathWinsWhenExecutable()
func testMissingExplicitPathFallsThroughToCandidates()
func testNonExecutableCandidateRejected()
func testVersionParsedFromFakeBinary()
```

```swift
func testEchoCapturesStdoutAndExitCode()
func testNonZeroExitIsReported()
func testTimeoutTerminatesChildAndThrowsTimedOut()
func testStderrCapturedConcurrentlyWithoutDeadlock()  // child writes 1MB to stderr
func testLaunchFailureThrowsNotCrash()
```

- [ ] **Step 2: Write failing ClaudeProcessService tests** using a temp `/bin/sh` script that emits init/assistant/result, reads one stdin line, emits a second assistant, then exits. Assert events arrive (with a 3s timeout helper), `send` writes the NDJSON line (script echoes it to a file for assertion), `stop()` returns, and state transitions `starting → running → stopped`. Add cases: a child that exits mid-turn → `.stateChanged(.stopped)` is emitted and no event handler crashes; a child that emits a `can_use_tool` request and then exits → the pending prompt is cancelled/denied (FakePrompter records `cancel` and the permission flow fails closed); a child writing 2 MB to stderr does not block stdout events. Environment sanitization itself is unit-tested in Task 8.

- [ ] **Step 3: Run to verify failures.**
- [ ] **Step 4: Implement.** Use `Process` + `Pipe`; set `readabilityHandler` feeding `AsyncStream<Data>`; consume with line splitting; drain stderr separately into `.stderrLine`; `terminationHandler` emits `.stateChanged(.stopped(exitCode:))`. `start` rejects double-start with `.failed`. `stop()` closes stdin, waits up to 5s for exit, then `terminate()`, then `kill(pid, SIGKILL)`; always clear handlers. `ControlChannel` write closure writes to stdin. On stdout EOF while running, emit stopped and fail pending prompts via `prompting.cancel` (or coordinator timeout).
- [ ] **Step 5: Run to verify pass; review diff (commit only if authorized).**

---

### Task 13: Transcript store, log store, formatters

**Files:**
- Create: `ADA-controller/Sources/AdaControllerCore/Services/TranscriptStore.swift`
- Create: `ADA-controller/Sources/AdaControllerCore/Services/LogStore.swift`
- Create: `ADA-controller/Sources/AdaControllerCore/Utilities/Formatters.swift`
- Test: `TranscriptStoreTests.swift`, `LogStoreTests.swift`

**Interfaces:**
- Produces: `TranscriptStore(directory:)` with `list()`, `load(id:)`, `save(_:)`, `delete(id:)`; sessions stored as `<uuid>.json`, 0600, dir 0700; list sorted updatedAt desc and skips corrupt files.
- Produces: `LogStore(capacity:fileURL:)` with `append(level:source:text:)`, `snapshot()`, `exportData()`, `maskSecrets(in:)`.
- Produces: `Formatters.relativeTime(_:now:)`, `Formatters.bytes(_:)`.

- [ ] **Step 1: Write failing tests** (roundtrip, sort order, corrupt file skipped, permission bits, log ring cap, masking through LogStore).
- [ ] **Step 2: Run to verify failure.**
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run to verify pass.**
- [ ] **Step 5: Review diff (commit only if authorized).**

---

### Task 14: UI shell, sidebar, chat, tool cards, composer

**Files:**
- Create: `ADA-controller/Sources/AdaControllerUI/AppState.swift`
- Create: `ADA-controller/Sources/AdaControllerUI/ChatController.swift`
- Create: `ADA-controller/Sources/AdaControllerUI/Views/MainWindowView.swift`
- Create: `SidebarView.swift`, `ChatView.swift`, `MessageRowView.swift`, `ToolCallCardView.swift`, `ComposerView.swift`, `EmptyStateView.swift`, `RelayStatusView.swift`, `RawEventsView.swift`
- Create: `ADA-controller/Sources/AdaControllerUI/Theme/ViewModifiers.swift`
- Modify: `ADA-controller/Sources/AdaControllerApp/AdaControllerApp.swift` (real root), create `AppCommands.swift`
- Test: no unit tests; build + launch smoke.

**Interfaces:**
- `AppState: ObservableObject` (@MainActor): published `config`, `snapshot`, `sessions`, `activeSession`, `permissionRequest`, `fatalError`, `logs`; methods `start()`, `newChat()`, `open(_:)`, `send(_:)`, `stopTurn()`, `resolvePermission(_:)`, `save(config:)`, `testConnection()`, `refreshMachines()`, `importFromAdaLocal()`, `importCredentials()`, `quit()`.
- `ChatController: ObservableObject` (@MainActor): owns `ClaudeProcessService`, `ChatEventReducer`, `TranscriptStore` persistence; published `messages`, `streamingText`, `toolProgress`, `state`, `rawEvents`, `focusMachine`, `model`; methods `begin(session:config:token:)`, `send(_:)`, `interrupt()`, `setModel(_:)`, `setPermissionMode(_:)`, `shutdown()`.
- `PermissionCoordinator` is owned by `AppState`; `AppState` consumes `updates()` and sets `permissionRequest`; sheet calls `resolve`.

**UI requirements to implement:**
- `NavigationSplitView`; sidebar with relay status card (material background, status dot, popover with error/traffic/reconnect), machines section with status dots and refresh, sessions section with new-chat button, log entry.
- Chat: LazyVStack messages; user bubbles right with `.regularMaterial`; assistant Markdown via `AttributedString(markdown:)`; thinking `DisclosureGroup`; tool card with icon/name/machine/summary, disclosure showing input JSON + output (monospaced, truncate display at 20k chars with “展开全部”); progress elapsed from `toolProgress`; result summary row (model/cost/tokens/duration); streaming text cursor; scroll follow with “回到最新” pill.
- Composer: TextEditor 1–8 lines, send ⌘↩, stop button while running (interrupt), model menu (live), effort menu labeled 下一会话, focus machine picker; disabled with explanation when Claude not running.
- Permission sheet: `.sheet` with material background, tool name, formatted input, deny/allow once/allow session buttons; keyboard default on Deny (Esc denies).
- Raw events sheet: last 500 raw lines, monospaced, copy button.
- Settings button opens Settings scene.

- [ ] **Step 1: Implement AppState/ChatController wiring** with injected services (monitor, transcript, process factory, permission coordinator) so views stay thin.
- [ ] **Step 2: Implement views** per requirements; all colors via system semantic styles; no custom window chrome.
- [ ] **Step 3: Build**

Run: `xcodebuild ... build`
Expected: `BUILD SUCCEEDED` with no force-unwraps on external data.

- [ ] **Step 4: Launch smoke**

Run: `open ../build/ada-controller/Build/Products/Debug/ADA-controller.app`, wait 2s, confirm `pgrep -f ADA-controller` finds it, then quit via `osascript -e 'quit app "ADA-controller"'`. Capture a screenshot (`screencapture -x /tmp/ada-controller.png`) if the environment permits and inspect it. If GUI cannot be verified here, say so explicitly and keep the manual checklist in README.

- [ ] **Step 5: Review diff (commit only if authorized).**

---

### Task 15: Settings scene and permission UI wiring

**Files:**
- Create: `ADA-controller/Sources/AdaControllerUI/Settings/SettingsView.swift`
- Create: `GeneralSettingsTab.swift`, `MachinesSettingsTab.swift`, `AdvancedSettingsTab.swift`
- Create: `ADA-controller/Sources/AdaControllerUI/Views/PermissionSheet.swift`
- Modify: `AdaControllerApp.swift` (Settings scene), `AppState.swift`
- Test: no unit tests; build + manual.

**Interfaces:**
- `SettingsView` tabs: 一般 / 机器 / 高级, min size 620×460, standard Form/GroupBox.
- General: relay URL, token SecureField (“已保存在钥匙串” + 设置/清除), “测试连接”, Claude 路径 + 自动检测 + 版本 + 登录状态 (`claude auth status` via ProcessRunner with 5s timeout), model/effort pickers, permission mode picker with explanatory footnote, inherit toggle with warning, workspace folder picker.
- Machines: list rows with status dot, add/remove, refresh, import buttons.
- Advanced: environment key/value editor (values masked, stored in Keychain on save), remote-tools-approval toggle, custom system prompt TextEditor, log viewer + export, open data directory button.
- Permission sheet as in Task 14.

- [ ] **Step 1: Implement settings with draft state** (edits apply on 保存; token/env writes go to Keychain; validation errors inline).
- [ ] **Step 2: Wire test connection** (temporary RelayConnection or monitor config swap) and login status detection.
- [ ] **Step 3: Build.**
- [ ] **Step 4: Launch and manually exercise:** open settings ⌘,, add machine, save, verify config file 0600 and token absent from JSON, toggle inherit off, verify launch args via logs (add a debug log line for the args, masked).
- [ ] **Step 5: Review diff (commit only if authorized).**

---

### Task 16: Release scripts, README, full verification

**Files:**
- Create: `ADA-controller/scripts/release.sh`
- Create: `ADA-controller/scripts/notarize.sh`
- Create: `ADA-controller/scripts/verify-app.sh`
- Modify: `ADA-controller/scripts/build.sh`
- Fill: `ADA-controller/README.md`
- Modify: `ADA-controller/.gitignore` if needed

**Interfaces:**
- `release.sh`: xcodegen generate; `xcodebuild archive` with `ARCHS="arm64 x86_64"` `ONLY_ACTIVE_ARCH=NO`; export with `METHOD=developer-id` when `DEVELOPER_ID` set, else retain ad-hoc; re-sign nested `ada-mcp` before app; `codesign --deep --force --options runtime --timestamp` for notarization; output to `dist/`.
- `notarize.sh`: accepts `--keychain-profile <profile>` or `NOTARY_KEY_ID/ISSUER/P8` env; `xcrun notarytool submit --wait`, `stapler staple`, `spctl --assess -vv`, `codesign --verify --deep --strict`.
- `verify-app.sh`: checks bundle structure, helper presence/executability, Info.plist values, `codesign` validity, `spctl` result when notarized.

**README must contain:** overview + architecture diagram, directory tree, per-module description, Assets 说明, first-run setup (relay URL/token import, CLI login/API key, permissions), build steps, test command, release + notarization step-by-step (app-specific password/profile or ASC API key), ad-hoc Gatekeeper workaround (`xattr -dr com.apple.quarantine` only for self-built), security model (Keychain, inherited settings disclosure, fail-closed permissions), troubleshooting (CLI not found/not logged in, relay 401, machine offline, no MCP tools), limitations (no live remote stdout, no port forwarding, one active session).

- [ ] **Step 1: Write scripts with `set -euo pipefail` and clear error messages.**
- [ ] **Step 2: Write README.**
- [ ] **Step 3: Full verification**

Run, from `ADA-controller/`:
```
xcodegen generate
xcodebuild -project ADA-controller.xcodeproj -scheme AdaControllerApp -configuration Debug -derivedDataPath ../build/ada-controller test
./scripts/build.sh
./scripts/release.sh
./scripts/verify-app.sh ../dist/ADA-controller.app
```
Expected: all unit tests pass; app builds; release bundle is universal (`lipo -archs` shows `x86_64 arm64`); verify script reports valid signature and helper present. Notarization is only run if credentials are provided.

- [ ] **Step 4: Manual acceptance (document results in README checklist):** connect to `wss://relay.zaowu.team` with a client token; machine `win-pc` shows online; ask “列出 win-pc 的进程”; tool card returns; trigger a local Bash permission, deny then allow; kill claude → UI recovers; dark mode and resizing.
- [ ] **Step 5: Final diff review; report what is verified vs not verified (notarization, real relay, auth) to the user.**

---

## Self-Review Notes

- Spec coverage: §6.1 modules → Tasks 2-15; §6.2 models → Tasks 2,5,9,10; §6.3 monitor → Task 5; §6.4 locator → Task 15; §6.5 process/control → Tasks 8,9,11,12; §6.6 helper → Tasks 6,7; §6.7 control channel → Task 11; §6.8 config/secrets → Tasks 2,3,4; §6.9 transcripts → Task 13; §6.10 logs → Task 3,13; §7 UI → Tasks 14,15; §8 security → Tasks 3,8,11,15; §9 packaging → Tasks 1,16; §10 tests → all tasks; §11 delivery → Tasks 1,16.
- Deliberate scope: copied relay/routing code is covered by AdaCore tests and one monitor test; full protocol regression stays in AdaCore. UI has build/launch smoke plus a manual checklist, not automated UI tests.
- Type names are pinned in Interfaces blocks; later tasks must use them verbatim (`ChatController`, `PermissionCoordinator`, `ClaudeProcessService`, `MCPHelperConfig`).
