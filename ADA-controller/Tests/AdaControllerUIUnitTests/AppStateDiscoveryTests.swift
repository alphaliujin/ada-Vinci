import XCTest
@testable import AdaControllerUI
@testable import AdaControllerCore

/// AppState 层的行为测试：自动发现并入机器列表、新建会话门控、停止监控后的状态清理。
@MainActor
final class AppStateDiscoveryTests: XCTestCase {
    private var tempDir: URL!
    private var state: AppState!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ada-appstate-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        // AppPaths 每次访问都读取该环境变量：测试不触碰真实 Application Support。
        setenv("ADA_CONTROLLER_SUPPORT", tempDir.path, 1)

        let configStore = ConfigStore(url: tempDir.appendingPathComponent("config.json"))
        try configStore.save(AppConfig()) // 默认 machines: []、直连为空
        state = AppState(
            configStore: configStore,
            secretStore: InMemorySecretStore(),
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
}
