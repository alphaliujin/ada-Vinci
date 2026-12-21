import XCTest
@testable import AdaControllerUI
@testable import AdaControllerCore

/// AppState 层的行为测试：自动发现并入机器列表、新建会话门控、停止监控后的状态清理。
@MainActor
final class AppStateDiscoveryTests: XCTestCase {
    private var tempDir: URL!
    private var state: AppState!
    private var secrets: InMemorySecretStore!
    private let aliasBox = AliasCaptureBox()

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ada-appstate-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        // AppPaths 每次访问都读取该环境变量：测试不触碰真实 Application Support。
        setenv("ADA_CONTROLLER_SUPPORT", tempDir.path, 1)

        let configStore = ConfigStore(url: tempDir.appendingPathComponent("config.json"))
        try configStore.save(AppConfig()) // 默认 machines: []、直连为空
        secrets = InMemorySecretStore()
        state = AppState(
            configStore: configStore,
            secretStore: secrets,
            transcriptStore: TranscriptStore(directory: tempDir.appendingPathComponent("sessions")),
            logStore: LogStore(capacity: 100,
                               fileURL: tempDir.appendingPathComponent("logs.ndjson")),
            aliasClient: RelayAliasClient(fetch: { [aliasBox] in
                try await aliasBox.fetch($0)
            }))
        state.start()
        addTeardownBlock { [state] in
            await state?.shutdown()
        }
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func snapshot(discovered: [String]) -> MonitorSnapshot {
        MonitorSnapshot(
            relay: RelayStatus(state: .connected),
            machines: discovered.map { MachineStatus(name: $0, state: .online, channels: 0) },
            discoveredNames: Set(discovered),
            bytesIn: 0, bytesOut: 0, updatedAt: Date())
    }

    func testDiscoveredMachineMakesNewChatPresentPicker() throws {
        XCTAssertTrue(state.machines.isEmpty)
        state.apply(snapshot(discovered: ["box-2"]))

        XCTAssertEqual(state.machines.map(\.name), ["box-2"])
        XCTAssertTrue(state.isDiscoveredMachine("box-2"))

        state.requestNewChat()
        XCTAssertTrue(state.isNewChatPickerPresented,
                      "有自动发现的机器时应弹出主机选择框")
    }

    func testClearingTokenDropsDiscoveredRows() throws {
        state.apply(snapshot(discovered: ["box-2"]))
        XCTAssertTrue(state.isDiscoveredMachine("box-2"))

        state.clearClientToken()

        XCTAssertFalse(state.isDiscoveredMachine("box-2"),
                       "清除令牌后不应再把发现到的机器标记为在线自动机器")
        XCTAssertTrue(state.machines.isEmpty,
                      "没有配置与直连机器时，停止监控后列表应为空")
    }

    func testImportMachineTokenPublishesSummaryAndStoresKeychain() throws {
        let token = "A-0123456789abcdef"
        XCTAssertNil(state.importMachineToken(token, label: "办公室"))
        XCTAssertEqual(state.machineTokens.map(\.label), ["办公室"])
        XCTAssertNil(state.machineTokenError)

        let stored = try MachineTokenStore.load(from: secrets)
        XCTAssertEqual(stored.map(\.token), [token])
        XCTAssertFalse(String(describing: state.machineTokens).contains(token),
                       "公开摘要不得包含原始 token")
    }

    func testDuplicateMachineTokenRejected() {
        let token = "A-0123456789abcdef"
        XCTAssertNil(state.importMachineToken(token, label: "a"))
        XCTAssertNotNil(state.importMachineToken(" \(token) ", label: "b"))
        XCTAssertEqual(state.machineTokens.count, 1)
    }

    func testRemoveMachineTokenClearsKeychainList() throws {
        let token = "A-0123456789abcdef"
        XCTAssertNil(state.importMachineToken(token, label: "办公室"))
        let id = try XCTUnwrap(state.machineTokens.first?.id)

        XCTAssertNil(state.removeMachineToken(id: id))
        XCTAssertTrue(state.machineTokens.isEmpty)
        XCTAssertEqual(try MachineTokenStore.load(from: secrets), [])
    }

    func testCorruptMachineTokensSurfacesErrorAndSkipsMonitor() async throws {
        let corrupt = InMemorySecretStore()
        try corrupt.set("not-json", account: SecretAccounts.machineTokens)
        try corrupt.set("C-client-token-0123456789abcdef", account: SecretAccounts.clientToken)
        let store = ConfigStore(url: tempDir.appendingPathComponent("corrupt.json"))
        try store.save(AppConfig())
        let other = AppState(
            configStore: store,
            secretStore: corrupt,
            transcriptStore: TranscriptStore(
                directory: tempDir.appendingPathComponent("corrupt-sessions")),
            logStore: LogStore(capacity: 10,
                               fileURL: tempDir.appendingPathComponent("corrupt-logs.ndjson")))
        other.start()

        XCTAssertNotNil(other.machineTokenError)
        XCTAssertNil(other.snapshot, "导入列表损坏时不应启动监控")
        await other.shutdown()
    }

    func testOverLimitMachineTokensRemainRemovableWithoutOverwrite() async throws {
        let store = InMemorySecretStore()
        let items = (0..<257).map {
            ImportedMachineToken(id: UUID(), label: "token-\($0)",
                                 token: String(format: "A-%016x", $0))
        }
        try MachineTokenStore.save(items, to: store)
        let configStore = ConfigStore(url: tempDir.appendingPathComponent("overlimit.json"))
        try configStore.save(AppConfig())
        let other = AppState(
            configStore: configStore,
            secretStore: store,
            transcriptStore: TranscriptStore(
                directory: tempDir.appendingPathComponent("overlimit-sessions")),
            logStore: LogStore(capacity: 10,
                               fileURL: tempDir.appendingPathComponent("overlimit-logs.ndjson")))
        other.start()

        XCTAssertNotNil(other.machineTokenError)
        XCTAssertEqual(other.machineTokens.count, 257, "超限列表仍应展示以便逐项移除")
        XCTAssertNil(other.snapshot, "超限时不应启动监控")

        // 超限状态下导入不得覆盖旧列表（否则会静默丢失全部既有授权）。
        XCTAssertNotNil(other.importMachineToken("A-new-token-0123456789", label: "new"))
        XCTAssertEqual(try MachineTokenStore.loadForRepair(from: store).count, 257)

        let id = try XCTUnwrap(other.machineTokens.first?.id)
        XCTAssertNil(other.removeMachineToken(id: id))
        XCTAssertNil(other.machineTokenError, "移除到上限内后应清除错误")
        XCTAssertEqual(other.machineTokens.count, 256)
        XCTAssertEqual(try MachineTokenStore.load(from: store).count, 256)
        await other.shutdown()
    }

    func testImportFromAdaLocalMigratesValidMachineTokens() throws {
        // 已有 token 与文件内重复项都应被去重；非法项被跳过，而不是让整次导入失败。
        let existing = "A-existing-token-0123456789"
        let imported = "A-imported-token-0123456789"
        XCTAssertNil(state.importMachineToken(existing, label: "已导入"))

        let fixture = tempDir.appendingPathComponent("adalocal-migrate.json")
        try Data("""
        {
          "machineTokens": ["\(existing)", "\(imported)", "\(imported)",
                            "not-a-token", "A-short", 42]
        }
        """.utf8).write(to: fixture)

        let message = state.importFromAdaLocal(url: fixture)

        XCTAssertTrue(message.contains("被控端令牌"), "成功文案应包含迁移字段：\(message)")
        XCTAssertNil(state.machineTokenError)
        XCTAssertEqual(Set(state.machineTokens.map(\.label)), ["已导入", "AdaLocal 导入"])
        let stored = try MachineTokenStore.load(from: secrets)
        XCTAssertEqual(Set(stored.map(\.token)), [existing, imported])
    }

    func testImportFromAdaLocalRollsBackOnMachineTokenWriteFailure() async throws {
        let failing = FailingMachineTokenWriteStore()
        let oldClientToken = "C-old-token-0123456789abcdef"
        try failing.set(oldClientToken, account: SecretAccounts.clientToken)
        let initial = AppConfig(relayURL: "wss://old.example", machines: ["old-box"])
        let store = ConfigStore(url: tempDir.appendingPathComponent("rollback.json"))
        try store.save(initial)
        let other = AppState(
            configStore: store,
            secretStore: failing,
            transcriptStore: TranscriptStore(
                directory: tempDir.appendingPathComponent("rollback-sessions")),
            logStore: LogStore(capacity: 10,
                               fileURL: tempDir.appendingPathComponent("rollback-logs.ndjson")))
        other.start()

        let fixture = tempDir.appendingPathComponent("adalocal-rollback.json")
        try Data("""
        {
          "relayURL": "wss://new.example",
          "machines": ["new-box"],
          "clientToken": "C-new-token-0123456789abcdef",
          "machineTokens": ["A-imported-token-0123456789"]
        }
        """.utf8).write(to: fixture)

        let message = other.importFromAdaLocal(url: fixture)

        XCTAssertTrue(message.contains("导入失败"), "迁移失败应返回可操作错误：\(message)")
        XCTAssertEqual(other.config.relayURL, initial.relayURL, "失败后应回滚中继地址")
        XCTAssertEqual(other.config.machines, initial.machines, "失败后应回滚机器清单")
        XCTAssertEqual(try failing.get(account: SecretAccounts.clientToken), oldClientToken,
                       "失败后应回滚客户端令牌")
        XCTAssertEqual(try MachineTokenStore.load(from: failing), [],
                       "失败后不应留下部分迁移的 token")
        await other.shutdown()
    }

    // MARK: - 多智能体会话（AgentKind）

    func testRequestNewChatWithoutMachinesStillPresentsPicker() {
        XCTAssertTrue(state.machines.isEmpty)
        state.requestNewChat()
        XCTAssertTrue(state.isNewChatPickerPresented,
                      "未配置机器时也必须弹出选择框以选择智能体")
        state.cancelNewChat()
        XCTAssertFalse(state.isNewChatPickerPresented)
    }

    private func makeFakeExitScript() throws -> URL {
        let url = tempDir.appendingPathComponent("fake-exit-\(UUID().uuidString).sh")
        try "#!/bin/sh\nexit 0\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: url.path)
        return url
    }

    func testCreateNewChatRecordsAgentKindAndPersists() throws {
        let script = try makeFakeExitScript()
        let store = ConfigStore(url: tempDir.appendingPathComponent("agent-config.json"))
        try store.save(AppConfig(claudeBinaryPath: script.path,
                                 hermesBinaryPath: script.path))
        let transcripts = TranscriptStore(directory: tempDir.appendingPathComponent("agent-sessions"))
        let other = AppState(
            configStore: store,
            secretStore: InMemorySecretStore(),
            transcriptStore: transcripts,
            logStore: LogStore(capacity: 10,
                               fileURL: tempDir.appendingPathComponent("agent-logs.ndjson")))
        other.start()
        addTeardownBlock { await other.shutdown() }

        other.createNewChat(boundMachines: [], agent: .hermes)
        XCTAssertEqual(other.activeSession?.agentKind, .hermes)
        let id = try XCTUnwrap(other.activeSession?.id)
        let saved = try transcripts.load(id: id)
        XCTAssertEqual(saved.agentKind, .hermes)
    }

    func testCreateNewChatDefaultsToClaude() throws {
        let script = try makeFakeExitScript()
        let store = ConfigStore(url: tempDir.appendingPathComponent("claude-config.json"))
        try store.save(AppConfig(claudeBinaryPath: script.path))
        let transcripts = TranscriptStore(directory: tempDir.appendingPathComponent("claude-sessions"))
        let other = AppState(
            configStore: store,
            secretStore: InMemorySecretStore(),
            transcriptStore: transcripts,
            logStore: LogStore(capacity: 10,
                               fileURL: tempDir.appendingPathComponent("claude-logs.ndjson")))
        other.start()
        addTeardownBlock { await other.shutdown() }

        other.createNewChat(boundMachines: [])
        XCTAssertEqual(other.activeSession?.agentKind, .claude)
    }
}

/// 模拟 Keychain 写入被控端 token 失败，其余账户正常。
private final class FailingMachineTokenWriteStore: SecretStoring, @unchecked Sendable {
    private let inner = InMemorySecretStore()

    func set(_ value: String?, account: String) throws {
        if account == SecretAccounts.machineTokens, value != nil {
            throw TestSecretError.writeFailed
        }
        try inner.set(value, account: account)
    }

    func get(account: String) throws -> String? {
        try inner.get(account: account)
    }

    private enum TestSecretError: Error, LocalizedError {
        case writeFailed
        var errorDescription: String? { "模拟钥匙串写入失败" }
    }
}

/// 设置草稿与外部配置变更的合并语义：只有用户实际编辑过的字段才能覆盖
/// 保存瞬间的最新配置，避免设置窗口开着时侧栏导入的 relay/机器被回滚。

@MainActor
final class AppStateAliasTests: XCTestCase {
    private var tempDir: URL!
    private var state: AppState!
    private var secrets: InMemorySecretStore!
    private let aliasBox = AliasCaptureBox()

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ada-alias-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        setenv("ADA_CONTROLLER_SUPPORT", tempDir.path, 1)
        let configStore = ConfigStore(url: tempDir.appendingPathComponent("config.json"))
        try configStore.save(AppConfig())
        secrets = InMemorySecretStore()
        state = AppState(
            configStore: configStore,
            secretStore: secrets,
            transcriptStore: TranscriptStore(directory: tempDir.appendingPathComponent("sessions")),
            logStore: LogStore(capacity: 100,
                               fileURL: tempDir.appendingPathComponent("logs.ndjson")),
            aliasClient: RelayAliasClient(fetch: { [aliasBox] in
                try await aliasBox.fetch($0)
            }),
            aliasRetryDelays: [.milliseconds(30)])
        state.start()
        addTeardownBlock { [state] in
            await state?.shutdown()
        }
    }

    override func tearDown() async throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    func testAliasOverridesMachineLabelAndPersistsLocally() throws {
        state.apply(MonitorSnapshot(
            relay: RelayStatus(state: .connected),
            machines: [MachineStatus(name: "box-2", state: .online, channels: 0)],
            discoveredNames: ["box-2"], bytesIn: 0, bytesOut: 0, updatedAt: Date()))
        XCTAssertEqual(state.machines.first?.label, "box-2")

        XCTAssertNil(state.setMachineAlias("办公室 Windows", forMachine: "box-2"))
        XCTAssertEqual(state.alias(forMachine: "box-2"), "办公室 Windows")
        XCTAssertEqual(state.machines.first?.label, "办公室 Windows")
        XCTAssertEqual(state.config.machineAliases["box-2"], "办公室 Windows")
        let stored = try ConfigStore(url: tempDir.appendingPathComponent("config.json")).load()
        XCTAssertEqual(stored.machineAliases["box-2"], "办公室 Windows")

        XCTAssertNotNil(state.setMachineAlias("   ", forMachine: "box-2"))
        XCTAssertEqual(state.alias(forMachine: "box-2"), "办公室 Windows")

        XCTAssertNil(state.setMachineAlias(nil, forMachine: "box-2"))
        XCTAssertNil(state.alias(forMachine: "box-2"))
        XCTAssertEqual(state.machines.first?.label, "box-2")
    }

    func testBindingDisplayTextUsesAliasAndFallsBackToName() throws {
        state.apply(MonitorSnapshot(
            relay: RelayStatus(state: .connected),
            machines: [MachineStatus(name: "CDG-S", state: .online, channels: 0)],
            discoveredNames: ["CDG-S"], bytesIn: 0, bytesOut: 0, updatedAt: Date()))
        XCTAssertNil(state.setMachineAlias("CDG 融合-S", forMachine: "CDG-S"))

        XCTAssertEqual(state.bindingDisplayText(["CDG-S"]), "CDG 融合-S",
                       "会话绑定展示应使用机器别名而不是路由键")
        XCTAssertEqual(state.bindingDisplayText(["CDG-S", "unknown-host"]),
                       "CDG 融合-S、unknown-host",
                       "未知机器回落原名")
        XCTAssertEqual(state.bindingDisplayText([]), "")

        // 机器离线/不在当前快照时，仍应使用本地保存的别名。
        state.apply(MonitorSnapshot(
            relay: RelayStatus(state: .connected), machines: [],
            discoveredNames: [], bytesIn: 0, bytesOut: 0, updatedAt: Date()))
        XCTAssertEqual(state.bindingDisplayText(["CDG-S"]), "CDG 融合-S",
                       "离线机器的会话绑定展示也应使用别名")
    }

    func testAliasSyncRetriesAfterFailure() async throws {
        aliasBox.setFailures(2)
        XCTAssertNil(state.save(config: AppConfig(relayURL: "ws://127.0.0.1:1",
                                                  machines: ["box-2"]),
                                token: "C-client-token", environmentValues: [:]))
        XCTAssertNil(state.setMachineAlias("办公室", forMachine: "box-2"))

        let synced = try await aliasBox.waitForRequests(count: 3)
        XCTAssertTrue(synced, "同步失败后应自动重试直到成功")
        let bodies: [[String: String]] = aliasBox.requests.compactMap { request in
            guard let data = request.httpBody else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: String]
        }
        XCTAssertEqual(bodies.count, 3)
        XCTAssertEqual(bodies.last?["alias"], "办公室",
                       "最后一次重试应携带最新别名")
    }

    func testAliasSyncStopsRetryingOnPermanentHTTPError() async throws {
        aliasBox.setForcedStatusCode(400)
        XCTAssertNil(state.save(config: AppConfig(relayURL: "ws://127.0.0.1:1",
                                                  machines: ["box-2"]),
                                token: "C-client-token", environmentValues: [:]))
        XCTAssertNil(state.setMachineAlias("办公室", forMachine: "box-2"))

        let requested = try await aliasBox.waitForRequests(count: 1)
        XCTAssertTrue(requested)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(aliasBox.requests.count, 1, "4xx 永久错误不应继续重试")
    }

    func testAliasSyncsToRelayWithClientToken() async throws {
        XCTAssertNil(state.save(config: AppConfig(relayURL: "ws://127.0.0.1:1",
                                                  machines: ["box-2"]),
                                token: "C-client-token", environmentValues: [:]))
        XCTAssertNil(state.setMachineAlias("办公室", forMachine: "box-2"))
        let synced = try await aliasBox.waitForRequests(count: 1)
        XCTAssertTrue(synced, "应同步别名到 relay")
        let setRequest = try XCTUnwrap(aliasBox.requests.first)
        XCTAssertEqual(setRequest.httpMethod, "PUT")
        XCTAssertEqual(setRequest.url?.path, "/api/discovery/machines/box-2/alias")
        XCTAssertEqual(setRequest.value(forHTTPHeaderField: "Authorization"), "Bearer C-client-token")
        let setBody = try JSONSerialization.jsonObject(
            with: try XCTUnwrap(setRequest.httpBody)) as? [String: String]
        XCTAssertEqual(setBody?["alias"], "办公室")

        XCTAssertNil(state.setMachineAlias(nil, forMachine: "box-2"))
        let cleared = try await aliasBox.waitForRequests(count: 2)
        XCTAssertTrue(cleared)
        let clearBody = try JSONSerialization.jsonObject(
            with: try XCTUnwrap(aliasBox.requests[1].httpBody)) as? [String: String]
        XCTAssertEqual(clearBody?["alias"], "", "恢复原名应通知 relay 清除别名")
    }
}

private final class AliasCaptureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [URLRequest] = []
    private var failuresRemaining = 0
    private var forcedStatusCode: Int?
    var requests: [URLRequest] {
        lock.lock(); defer { lock.unlock() }; return stored
    }
    func setFailures(_ count: Int) {
        lock.lock(); failuresRemaining = count; lock.unlock()
    }
    func setForcedStatusCode(_ code: Int?) {
        lock.lock(); forcedStatusCode = code; lock.unlock()
    }
    func fetch(_ request: URLRequest) async throws -> (Data, URLResponse) {
        lock.lock()
        stored.append(request)
        let shouldFail = failuresRemaining > 0
        if shouldFail { failuresRemaining -= 1 }
        let statusCode = forcedStatusCode ?? 200
        lock.unlock()
        if shouldFail { throw URLError(.cannotConnectToHost) }
        let response = HTTPURLResponse(url: request.url!, statusCode: statusCode,
                                       httpVersion: nil, headerFields: nil)!
        return (Data(), response)
    }
    func waitForRequests(count: Int, timeout: TimeInterval = 3) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if requests.count >= count { return true }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return requests.count >= count
    }
}

final class SettingsDraftMergeTests: XCTestCase {
    private func makeConfig() -> AppConfig {
        var config = AppConfig()
        config.relayURL = "wss://old.example"
        config.machines = ["m1"]
        return config
    }

    func testUnchangedDraftPreservesExternalImport() {
        let old = makeConfig()
        let draft = SettingsDraft(config: old, tokenPresent: true, environmentValues: [:])

        var current = old
        current.relayURL = "wss://imported.example"
        current.machines = ["m2"]

        let merged = draft.makeConfig(preserving: current)
        XCTAssertEqual(merged.relayURL, "wss://imported.example")
        XCTAssertEqual(merged.machines, ["m2"])
    }

    func testEditedDraftWinsOverExternalImport() {
        let old = makeConfig()
        var draft = SettingsDraft(config: old, tokenPresent: true, environmentValues: [:])
        draft.relayURL = "wss://edited.example"

        var current = old
        current.relayURL = "wss://imported.example"

        let merged = draft.makeConfig(preserving: current)
        XCTAssertEqual(merged.relayURL, "wss://edited.example")
        XCTAssertEqual(merged.machines, ["m1"], "未编辑的机器清单保留旧值")
    }

    func testRemoteApprovalToggleSetsPermissionMode() {
        var old = makeConfig()
        old.remoteToolsRequireApproval = false
        var draft = SettingsDraft(config: old, tokenPresent: true, environmentValues: [:])
        draft.remoteToolsRequireApproval = true

        let merged = draft.makeConfig(preserving: old)
        XCTAssertTrue(merged.remoteToolsRequireApproval)
        XCTAssertEqual(merged.permissionMode, .ask)
    }

    func testSessionLogPathValidationAndSave() {
        var config = makeConfig()
        config.sessionLogPath = "/tmp/old-logs"
        var draft = SettingsDraft(config: config, tokenPresent: true, environmentValues: [:])

        XCTAssertNil(draft.validation.sessionLogError)
        draft.sessionLogPath = "relative/path"
        XCTAssertNotNil(draft.validation.sessionLogError)
        XCTAssertFalse(draft.validation.isValid)

        draft.sessionLogPath = "~/ADA-logs"
        XCTAssertNil(draft.validation.sessionLogError)
        let merged = draft.makeConfig(preserving: config)
        XCTAssertEqual(merged.sessionLogPath, "~/ADA-logs")
        draft.commitAfterSave(tokenSaved: false, savedConfig: merged)
        XCTAssertEqual(draft.sessionLogPath, "~/ADA-logs")

        draft.sessionLogPath = "   "
        XCTAssertNil(draft.validation.sessionLogError)
        let disabled = draft.makeConfig(preserving: merged)
        XCTAssertNil(disabled.sessionLogPath, "清空路径应停用会话日志")
    }

    func testCommitAfterSaveAdoptsMergedConfigAsNewBaseline() {
        let old = makeConfig()
        var draft = SettingsDraft(config: old, tokenPresent: true, environmentValues: [:])

        var current = old
        current.relayURL = "wss://imported.example"
        let merged = draft.makeConfig(preserving: current)
        draft.commitAfterSave(tokenSaved: false, savedConfig: merged)

        // 第二次保存不能把第一次保存时保留的导入值再回滚掉。
        let second = draft.makeConfig(preserving: merged)
        XCTAssertEqual(second.relayURL, "wss://imported.example")
    }



    // MARK: - 默认智能体与 Hermes CLI 路径

    func testSettingsDraftRoundTripsDefaultAgentAndHermesPath() {
        var old = makeConfig()
        old.defaultAgent = .hermes
        old.hermesBinaryPath = "/opt/hermes-acp"
        var draft = SettingsDraft(config: old, tokenPresent: false, environmentValues: [:])
        XCTAssertEqual(draft.defaultAgent, .hermes)
        XCTAssertEqual(draft.hermesBinaryPath, "/opt/hermes-acp")

        var current = old
        current.defaultAgent = .claude
        current.hermesBinaryPath = "/external/hermes-acp"
        let merged = draft.makeConfig(preserving: current)
        XCTAssertEqual(merged.defaultAgent, .claude, "未编辑的草稿不覆盖外部改动")
        XCTAssertEqual(merged.hermesBinaryPath, "/external/hermes-acp")

        draft.commitAfterSave(tokenSaved: false, savedConfig: merged)
        XCTAssertEqual(draft.defaultAgent, .claude)
        XCTAssertEqual(draft.hermesBinaryPath, "/external/hermes-acp")
    }

    func testSettingsDraftOnlyWritesChangedAgentFields() {
        var old = makeConfig()
        old.hermesBinaryPath = "/opt/hermes-acp"
        var draft = SettingsDraft(config: old, tokenPresent: false, environmentValues: [:])
        draft.defaultAgent = .hermes
        draft.hermesBinaryPath = "  /my/hermes-acp  "
        let merged = draft.makeConfig(preserving: old)
        XCTAssertEqual(merged.defaultAgent, .hermes)
        XCTAssertEqual(merged.hermesBinaryPath, "/my/hermes-acp")

        draft.hermesBinaryPath = "   "
        let cleared = draft.makeConfig(preserving: old)
        XCTAssertNil(cleared.hermesBinaryPath, "清空路径应写回 nil")
    }

}
