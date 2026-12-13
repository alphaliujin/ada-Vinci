import XCTest
@testable import AdaControllerUI
@testable import AdaControllerCore

/// AppState 层的行为测试：自动发现并入机器列表、新建会话门控、停止监控后的状态清理。
@MainActor
final class AppStateDiscoveryTests: XCTestCase {
    private var tempDir: URL!
    private var state: AppState!
    private var secrets: InMemorySecretStore!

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
                               fileURL: tempDir.appendingPathComponent("logs.ndjson")))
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
}

/// 设置草稿与外部配置变更的合并语义：只有用户实际编辑过的字段才能覆盖
/// 保存瞬间的最新配置，避免设置窗口开着时侧栏导入的 relay/机器被回滚。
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
}
