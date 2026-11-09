import XCTest
@testable import AdaLocalCore

final class DaemonCLITests: XCTestCase {
    /// shim 会先写 hello，紧接着把 stdin 的数据写入 socket；两者常被内核
    /// 合并为同一次读取。daemon 必须能处理这种流水线时序。
    func testMCPHelloAndRequestInSameWrite() async throws {
        let dir = URL(fileURLWithPath: "/tmp/ada-daemon-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let socketPath = dir.appendingPathComponent("ada-local.sock").path
        let cfg = LocalFileConfig(relayURL: "https://x.test", clientToken: "tok-123456",
                                  machines: ["win-pc"], forwards: [])
        let daemon = LocalDaemon(config: cfg, socketPath: socketPath,
                                 relay: FakeRelay(), router: FakeDaemonRouter(),
                                 forwards: FakeForwarder())
        try await daemon.start()
        defer { Task { await daemon.stop() } }

        let handle = try connectUnixSocket(path: socketPath)
        defer { try? handle.close() }
        var payload = Data(#"{"type":"mcp"}"#.utf8)
        payload.append(0x0a)
        payload.append(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8))
        payload.append(0x0a)
        try handle.write(contentsOf: payload)

        // 用 POSIX recv：本机 Foundation 的 FileHandle.read(upToCount:)
        // 在 socket 上即使已有数据也会阻塞。
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(handle.fileDescriptor, SOL_SOCKET, SO_RCVTIMEO, &tv,
                   socklen_t(MemoryLayout<timeval>.size))
        var response = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            let n = recv(handle.fileDescriptor, &buf, buf.count, 0)
            if n > 0 {
                response.append(contentsOf: buf[0..<n])
                if response.contains(0x0a) { break }
            } else if n == 0 {
                break
            } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                break
            }
        }
        XCTAssertTrue(String(decoding: response, as: UTF8.self).contains("\"id\":1"),
                      "未收到 initialize 响应: \(String(decoding: response, as: UTF8.self))")
    }

    func testMachinesStatusAndForwardAddPersist() async throws {
        // /var/folders/... 下的临时目录加上 UUID 会超过 sockaddr_un.sun_path
        // 的 104 字节上限，这里用短路径的 /tmp。
        let dir = URL(fileURLWithPath: "/tmp/ada-daemon-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let configURL = dir.appendingPathComponent("config.json")
        let socketPath = dir.appendingPathComponent("ada-local.sock").path
        let cfg = LocalFileConfig(relayURL: "https://x.test", clientToken: "tok-123456",
                                  machines: ["win-pc", "linux-server"], forwards: [])
        try LocalConfigStore.save(cfg, to: configURL)

        let forwarder = FakeForwarder()
        let daemon = LocalDaemon(config: cfg, configURL: configURL, socketPath: socketPath,
                                 relay: FakeRelay(), router: FakeDaemonRouter(), forwards: forwarder)
        try await daemon.start()
        defer { Task { await daemon.stop() } }

        let machines = try await CLIClient.request(["command": "machines"], socketPath: socketPath)
        XCTAssertTrue(machines.ok)
        let rows = machines.data as? [[String: Any]]
        XCTAssertEqual(rows?.count, 2)
        XCTAssertEqual(rows?.first?["name"] as? String, "win-pc")

        let add = try await CLIClient.request([
            "command": "forward.add", "listenPort": 3000,
            "machine": "win-pc", "remotePort": 5432,
        ], socketPath: socketPath)
        XCTAssertTrue(add.ok)
        let reloaded = try LocalConfigStore.load(from: configURL)
        XCTAssertEqual(reloaded.forwards.first?.listenPort, 3000)
        XCTAssertEqual(reloaded.forwards.first?.dialAddr, "127.0.0.1:5432")
        let attrs = try FileManager.default.attributesOfItem(atPath: configURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let list = try await CLIClient.request(["command": "forward.list"], socketPath: socketPath)
        XCTAssertTrue(list.ok)
        XCTAssertEqual((list.data as? [[String: Any]])?.first?["listenPort"] as? Int, 3000)

        let status = try await CLIClient.request(["command": "status"], socketPath: socketPath)
        XCTAssertTrue(status.ok)
        XCTAssertEqual((status.data as? [String: Any])?["relay"] as? String, "connected")

        let remove = try await CLIClient.request([
            "command": "forward.remove", "listenPort": 3000,
        ], socketPath: socketPath)
        XCTAssertTrue(remove.ok)
        XCTAssertTrue(try LocalConfigStore.load(from: configURL).forwards.isEmpty)
    }

    /// relay 不在 connected 状态时，`machines` 不能调用 refresh——
    /// 否则每台机器都会等满 waitConnected 超时，CLI 阻塞 ~10s/台。
    /// 此时应直接返回缓存的 statuses。
    func testMachinesUsesCachedStatusesWhenRelayNotConnected() async throws {
        let dir = URL(fileURLWithPath: "/tmp/ada-daemon-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let configURL = dir.appendingPathComponent("config.json")
        let socketPath = dir.appendingPathComponent("ada-local.sock").path
        let cfg = LocalFileConfig(relayURL: "https://x.test", clientToken: "tok-123456",
                                  machines: ["win-pc"], forwards: [])
        try LocalConfigStore.save(cfg, to: configURL)

        let relay = FakeRelay(state: .reconnecting)
        let router = FakeDaemonRouter()
        let daemon = LocalDaemon(config: cfg, configURL: configURL, socketPath: socketPath,
                                 relay: relay, router: router, forwards: FakeForwarder())
        try await daemon.start()
        defer { Task { await daemon.stop() } }

        // start() 会异步 refresh 一次（与 relay 状态无关）；等它完成后清零，
        // 后续计数只反映 machines 命令本身。
        try await waitForStartupRefresh(router)
        await router.resetRefreshCount()

        let machines = try await CLIClient.request(["command": "machines"], socketPath: socketPath)
        XCTAssertTrue(machines.ok)
        let refreshCount = await router.refreshCount
        XCTAssertEqual(refreshCount, 0, "relay 未连接时 machines 不应触发 refresh")
        let rows = machines.data as? [[String: Any]]
        XCTAssertEqual(rows?.count, 1)
        XCTAssertEqual(rows?.first?["name"] as? String, "win-pc")
    }

    private func waitForStartupRefresh(_ router: FakeDaemonRouter) async throws {
        for _ in 0..<200 {
            if await router.refreshCount > 0 { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("daemon.start 应触发一次 refresh")
    }

    /// daemon 启动失败必须整体回滚：已启动的转发监听不能残留，
    /// socket 也不能留在"看似可用"的状态。
    func testStartFailureRollsBackForwardsAndSocket() async throws {
        let dir = URL(fileURLWithPath: "/tmp/ada-daemon-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let configURL = dir.appendingPathComponent("config.json")
        let socketPath = dir.appendingPathComponent("ada-local.sock").path
        let cfg = LocalFileConfig(relayURL: "https://x.test", clientToken: "tok-123456",
                                  machines: ["win-pc"], forwards: [])
        try LocalConfigStore.save(cfg, to: configURL)

        let forwarder = FailingForwarder()
        let daemon = LocalDaemon(config: cfg, configURL: configURL, socketPath: socketPath,
                                 relay: FakeRelay(), router: FakeDaemonRouter(), forwards: forwarder)
        do {
            try await daemon.start()
            XCTFail("forward 启动失败时 daemon.start 应抛错")
        } catch {
            XCTAssertEqual(error as? ForwardManagerError, .portInUse(8080))
        }
        XCTAssertTrue(forwarder.didStop, "启动失败必须调用 forwards.stop() 回滚已启动的监听")
        XCTAssertThrowsError(try connectUnixSocket(path: socketPath),
                             "启动失败后不应留下可连接的 socket")
    }

    /// 协议 v1 没有机器上下线推送：daemon 必须周期性刷新状态，
    /// 否则空闲回收后（或机器中途离线）面板会永远停在旧状态。
    func testDaemonPeriodicallyRefreshesMachines() async throws {
        let dir = URL(fileURLWithPath: "/tmp/ada-daemon-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let configURL = dir.appendingPathComponent("config.json")
        let socketPath = dir.appendingPathComponent("ada-local.sock").path
        let cfg = LocalFileConfig(relayURL: "https://x.test", clientToken: "tok-123456",
                                  machines: ["win-pc"], forwards: [])
        try LocalConfigStore.save(cfg, to: configURL)

        let router = FakeDaemonRouter()
        let daemon = LocalDaemon(config: cfg, configURL: configURL, socketPath: socketPath,
                                 relay: FakeRelay(state: .connected), router: router,
                                 forwards: FakeForwarder(),
                                 housekeepingInterval: .milliseconds(20))
        try await daemon.start()
        defer { Task { await daemon.stop() } }

        try await waitForStartupRefresh(router)
        await router.resetRefreshCount()

        for _ in 0..<300 {
            if await router.refreshCount > 0 { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("daemon 应周期性刷新机器状态")
    }
}

/// start 在“已启动一条转发”后失败，用于验证 daemon 启动回滚。
private final class FailingForwarder: ForwardManaging, @unchecked Sendable {
    var didStop = false
    func start(_ configs: [ForwardConfig]) async throws {
        throw ForwardManagerError.portInUse(8080)
    }
    func add(_ config: ForwardConfig) async throws {}
    func remove(port: UInt16) async {}
    func list() async -> [ForwardStatus] { [] }
    func stop() async { didStop = true }
}
