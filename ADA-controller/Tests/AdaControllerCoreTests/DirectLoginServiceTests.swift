// DirectLoginServiceTests.swift
// 直连登录验证与登记流程的契约测试。
//
// 覆盖：
// - 认证失败不写配置、不写密码；
// - 主机密钥冲突只尝试一次，不重试、不进入密码流程；
// - 取消的验证即使随后成功也不得提交；
// - 配置保存失败时回滚新写入的密码（清理失败需报告）；
// - 成功登记同时落盘机器与密码。
//
// 生产 SSH 进程不在单测中执行：使用可注入的假执行器/假验证器。

import Foundation
import XCTest
@testable import AdaControllerCore

final class DirectLoginServiceTests: XCTestCase {

    // MARK: - 假实现

    /// 记录调用并返回预置结果的假 SSH 执行器。
    final class FakeSSHExecutor: SSHProcessRunning, @unchecked Sendable {
        struct Invocation {
            let arguments: [String]
            let environment: [String: String]
            let password: String?
            let passwordFIFO: URL?
        }

        private let lock = NSLock()
        private(set) var invocations: [Invocation] = []
        private var results: [SSHProcessResult]
        private let error: Error?

        init(results: [SSHProcessResult] = [], error: Error? = nil) {
            self.results = results
            self.error = error
        }

        func run(executable: URL, arguments: [String], environment: [String: String],
                 passwordFIFO: URL?, password: String?, stdin: Data?,
                 timeout: Duration,
                 onStdout: (@Sendable (Data) -> Void)?,
                 onStderr: (@Sendable (Data) -> Void)?,
                 maxCollectedBytes: Int?) async throws -> SSHProcessResult {
            let result: SSHProcessResult? = lock.withLock {
                invocations.append(Invocation(arguments: arguments, environment: environment,
                                              password: password, passwordFIFO: passwordFIFO))
                return results.isEmpty ? nil : results.removeFirst()
            }
            if let error { throw error }
            guard let result else {
                throw DirectLoginError.sshFailure("fake 没有更多结果")
            }
            if let onStdout { onStdout(result.stdout) }
            if let onStderr { onStderr(result.stderr) }
            return result
        }
    }

    /// 预置结果的假验证器。
    struct FakeVerifier: DirectSSHVerifying {
        let outcome: Result<DirectPlatform, Error>

        func verify(_ machine: DirectMachine, password: String?) async throws -> DirectPlatform {
            try outcome.get()
        }
    }

    /// 可被外部放行的慢验证器：用于取消竞态。
    final class GatedVerifier: DirectSSHVerifying, @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var startedContinuation: CheckedContinuation<Void, Never>?
        private(set) var started = false

        func verify(_ machine: DirectMachine, password: String?) async throws -> DirectPlatform {
            await withCheckedContinuation { continuation in
                lock.lock()
                started = true
                startedContinuation?.resume()
                startedContinuation = nil
                self.continuation = continuation
                lock.unlock()
            }
            return .linux
        }

        func waitUntilStarted() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                if started {
                    lock.unlock()
                    continuation.resume()
                } else {
                    startedContinuation = continuation
                    lock.unlock()
                }
            }
        }

        func allowToFinish() {
            lock.lock()
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume()
        }
    }

    /// 删除时抛错的密钥存储：验证清理失败被报告。
    final class FailingDeleteSecretStore: SecretStoring, @unchecked Sendable {
        private var storage: [String: String] = [:]
        func set(_ value: String?, account: String) throws {
            if value == nil {
                throw SecretError.invalid("假删除失败")
            }
            storage[account] = value
        }
        func get(account: String) throws -> String? { storage[account] }
    }

    /// 读取成功、保存失败的最小配置存储：验证保存失败的回滚路径。
    struct FailingConfigSaver: ConfigSaving {
        var config = AppConfig()
        func loadOrDefault() throws -> AppConfig { config }
        func save(_ config: AppConfig) throws { throw ConfigError.io("假保存失败") }
    }

    // MARK: - 支撑

    private func makeMachine(host: String = "example.com",
                             usesPassword: Bool = true) -> DirectMachine {
        DirectMachine(name: "vps", host: host, usesPassword: usesPassword)
    }

    private func makeRegistrar(at directory: URL,
                               verifier: any DirectSSHVerifying,
                               secretStore: any SecretStoring = InMemorySecretStore())
    -> (DirectMachineRegistrar, ConfigStore, any SecretStoring) {
        let store = ConfigStore(url: directory.appendingPathComponent("config.json"))
        let registrar = DirectMachineRegistrar(configStore: store,
                                               secretStore: secretStore,
                                               verifier: verifier)
        return (registrar, store, secretStore)
    }

    // MARK: - 登记流程

    func testWrongPasswordWritesNothing() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let secretStore = InMemorySecretStore()
        let (registrar, store, _) = makeRegistrar(
            at: dir,
            verifier: FakeVerifier(outcome: .failure(DirectLoginError.authenticationFailed)),
            secretStore: secretStore)
        let machine = makeMachine()

        do {
            _ = try await registrar.add(machine, password: "wrong", current: AppConfig())
            XCTFail("认证失败必须抛错")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.url.path),
                           "认证失败不得写入 config.json")
            XCTAssertNil(try secretStore.get(account: SecretAccounts.directSSHPassword(id: machine.id)),
                         "认证失败不得写入密码")
        }
    }

    func testChangedHostKeyNeverRequestsPassword() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let knownHosts = dir.appendingPathComponent("known_hosts")
        try Data("example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample\n".utf8)
            .write(to: knownHosts)
        let executor = FakeSSHExecutor(results: [
            SSHProcessResult(exitCode: 255,
                             stdout: Data(),
                             stderr: Data("Host key verification failed.\n".utf8),
                             timedOut: false),
        ])
        let service = DirectLoginService(executor: executor,
                                         knownHostsURL: knownHosts,
                                         hostKeyConfirmer: { _ in true })

        do {
            _ = try await service.verify(makeMachine(), password: "secret")
            XCTFail("主机密钥冲突必须抛错")
        } catch DirectLoginError.hostKeyConflict {
            // 预期
        }

        XCTAssertEqual(executor.invocations.count, 1,
                       "主机密钥冲突不得触发重试或 Windows 二次探测")
        let invocation = try XCTUnwrap(executor.invocations.first)
        XCTAssertFalse(invocation.arguments.contains("secret"), "密码不得进入 argv")
        XCTAssertFalse(invocation.environment.values.contains("secret"),
                       "密码不得进入环境变量")
    }

    func testCancelledVerificationIgnoresLateSuccess() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let verifier = GatedVerifier()
        let secretStore = InMemorySecretStore()
        let (registrar, store, _) = makeRegistrar(at: dir, verifier: verifier,
                                                  secretStore: secretStore)
        let machine = makeMachine()

        let task = Task {
            try await registrar.add(machine, password: "pw", current: AppConfig())
        }
        await verifier.waitUntilStarted()
        task.cancel()
        verifier.allowToFinish()

        do {
            _ = try await task.value
            XCTFail("取消的验证必须抛 CancellationError")
        } catch is CancellationError {
            // 预期
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.url.path),
                       "取消后不得写入配置")
        XCTAssertNil(try secretStore.get(account: SecretAccounts.directSSHPassword(id: machine.id)),
                     "取消后不得遗留密码")
    }

    func testConfigSaveFailureRemovesNewSecret() async throws {
        let secretStore = InMemorySecretStore()
        let registrar = DirectMachineRegistrar(
            configStore: FailingConfigSaver(),
            secretStore: secretStore,
            verifier: FakeVerifier(outcome: .success(.linux)))
        let machine = makeMachine()

        do {
            _ = try await registrar.add(machine, password: "pw", current: AppConfig())
            XCTFail("配置保存失败必须抛错")
        } catch {
            XCTAssertNil(try secretStore.get(account: SecretAccounts.directSSHPassword(id: machine.id)),
                         "保存失败必须回滚刚写入的密码")
        }
    }

    func testSecretCleanupFailureIsReported() async throws {
        let registrar = DirectMachineRegistrar(
            configStore: FailingConfigSaver(),
            secretStore: FailingDeleteSecretStore(),
            verifier: FakeVerifier(outcome: .success(.linux)))

        do {
            _ = try await registrar.add(makeMachine(), password: "pw", current: AppConfig())
            XCTFail("必须抛错")
        } catch DirectRegistrationError.cleanupFailed {
            // 预期：不能把清理失败报告成单纯保存失败
        }
    }

    func testSuccessfulAddPersistsMachineAndSecret() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let secretStore = InMemorySecretStore()
        let (registrar, store, _) = makeRegistrar(
            at: dir,
            verifier: FakeVerifier(outcome: .success(.darwin)),
            secretStore: secretStore)
        let machine = makeMachine()

        let updated = try await registrar.add(machine, password: "pw", current: AppConfig())

        XCTAssertEqual(updated.directMachines, [machine])
        XCTAssertEqual(try store.load().directMachines, [machine])
        XCTAssertEqual(try secretStore.get(account: SecretAccounts.directSSHPassword(id: machine.id)),
                       "pw")
    }

    /// 普通连接失败（sshd 暂不可达）必须是瞬态错误，供监控映射为“离线”，
    /// 而不是被当成平台/配置问题暂停重试。
    func testCheckMapsConnectionFailureToTransientError() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let executor = FakeSSHExecutor(results: [
            SSHProcessResult(exitCode: 255, stdout: Data(),
                             stderr: Data("ssh: connect to host vps port 22: Connection refused\n".utf8),
                             timedOut: false),
        ])
        let service = DirectLoginService(executor: executor,
                                         knownHostsURL: dir.appendingPathComponent("kh"))
        let machine = makeMachine(usesPassword: false)

        do {
            _ = try await service.check(machine, password: nil)
            XCTFail("连接失败不应识别为平台")
        } catch let DirectLoginError.sshFailure(message) {
            XCTAssertTrue(message.contains("Connection refused") || message.contains("连接失败"),
                          message)
        }
    }

    /// 慢验证期间设置页新增了 relay 机器：保存时必须以最新配置为底，不能回退。
    func testAddMergesConfigChangedDuringVerification() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ConfigStore(url: dir.appendingPathComponent("config.json"))
        let initial = AppConfig(machines: ["win-pc"])
        try store.save(initial)
        let verifier = GatedVerifier()
        let registrar = DirectMachineRegistrar(configStore: store,
                                               secretStore: InMemorySecretStore(),
                                               verifier: verifier)
        let machine = makeMachine(usesPassword: false)

        let task = Task {
            try await registrar.add(machine, password: nil, current: initial)
        }
        await verifier.waitUntilStarted()

        var changed = initial
        changed.machines.append("mac-mini")
        try store.save(changed)

        verifier.allowToFinish()
        let updated = try await task.value

        XCTAssertEqual(updated.machines, ["win-pc", "mac-mini"],
                       "验证期间新增的 relay 机器不得被覆盖")
        let reloaded = try store.load()
        XCTAssertEqual(reloaded.machines, ["win-pc", "mac-mini"])
        XCTAssertEqual(reloaded.directMachines, [machine])
    }

    /// 删除直连机器时必须清掉该主机在应用 known_hosts 中的记录，否则
    /// “删除后重新添加”会一直撞到同一把旧密钥。
    func testForgetHostsRemovesOnlyMatchingEntries() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let knownHosts = dir.appendingPathComponent("known_hosts")
        let other = "other.example ssh-rsa AAAAB3NzaC1yc2EAAAA"
        try Data("""
        example.com ssh-ed25519 AAAAOLD
        \(other)
        [vps.example]:2222 ssh-ed25519 AAAAPORT

        """.utf8).write(to: knownHosts)
        let service = DirectLoginService(knownHostsURL: knownHosts)

        try service.forgetHosts(makeMachine(host: "example.com", usesPassword: false))
        let remaining = try String(contentsOf: knownHosts, encoding: .utf8)
        XCTAssertFalse(remaining.contains("example.com ssh-ed25519 AAAAOLD"))
        XCTAssertTrue(remaining.contains(other), "其他主机的记录不得被误删")
        XCTAssertTrue(remaining.contains("[vps.example]:2222"))

        // 幂等：重复删除不抛错。
        XCTAssertNoThrow(try service.forgetHosts(makeMachine(host: "example.com",
                                                             usesPassword: false)))
    }

    /// 用户确认新指纹后，trustHosts 替换同名旧记录，而不是追加两条互相矛盾的行。
    func testTrustHostsReplacesExistingEntryForSameHost() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let knownHosts = dir.appendingPathComponent("known_hosts")
        try Data("example.com ssh-rsa AAAAOLD\n".utf8).write(to: knownHosts)
        let service = DirectLoginService(knownHostsURL: knownHosts)
        let identity = HostIdentity(host: "example.com",
                                    keyType: "ssh-ed25519",
                                    fingerprint: "SHA256:new",
                                    knownHostsLine: "example.com ssh-ed25519 AAAANEW")

        try service.trustHosts([identity])
        let lines = try String(contentsOf: knownHosts, encoding: .utf8)
            .split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.filter { $0.hasPrefix("example.com ") },
                       ["example.com ssh-ed25519 AAAANEW"])
    }

    /// 强制重扫：即使 known_hosts 已有该主机，也应返回当前指纹供用户核对。
    func testPendingHostIdentitiesCanForceRescanWhenAlreadyStored() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let knownHosts = dir.appendingPathComponent("known_hosts")
        try Data("example.com ssh-ed25519 AAAAOLD\n".utf8).write(to: knownHosts)
        let keyLine = "example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample"
        let executor = FakeSSHExecutor(results: [
            SSHProcessResult(exitCode: 0, stdout: Data((keyLine + "\n").utf8),
                             stderr: Data(), timedOut: false),
        ])
        let service = DirectLoginService(executor: executor, knownHostsURL: knownHosts)
        let machine = makeMachine(host: "example.com", usesPassword: false)

        let identities = try await service.pendingHostIdentities(machine,
                                                                 replacingStored: true)
        XCTAssertEqual(identities.map(\.knownHostsLine), [keyLine])
        XCTAssertEqual(executor.invocations.count, 1)
    }

    /// 应用数据目录含空格（Application Support）：-o 值必须按 ssh_config 语法加引号，
    /// 否则 ssh 只读到空格前的一段，等同于没有 known_hosts。
    func testKnownHostsPathWithSpacesIsQuotedInSSHArguments() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let khDirectory = dir.appendingPathComponent("kh dir", isDirectory: true)
        try FileManager.default.createDirectory(at: khDirectory, withIntermediateDirectories: true)
        let knownHosts = khDirectory.appendingPathComponent("known_hosts")
        try Data("example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample\n".utf8)
            .write(to: knownHosts)
        let executor = FakeSSHExecutor(results: [
            SSHProcessResult(exitCode: 0, stdout: Data("Linux\n".utf8),
                             stderr: Data(), timedOut: false),
        ])
        let service = DirectLoginService(executor: executor, knownHostsURL: knownHosts)

        _ = try await service.verify(makeMachine(host: "example.com", usesPassword: false),
                                     password: nil)

        let arguments = try XCTUnwrap(executor.invocations.first).arguments
        XCTAssertTrue(arguments.contains("UserKnownHostsFile=\"\(knownHosts.path)\""),
                      "含空格的路径必须加引号：\(arguments)")
    }

    // MARK: - 首次信任
    func testPendingHostIdentitiesScanOnceThenTrustSkipsRescan() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let knownHosts = dir.appendingPathComponent("known_hosts")
        let keyLine = "example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample"
        let executor = FakeSSHExecutor(results: [
            SSHProcessResult(exitCode: 0,
                             stdout: Data((keyLine + "\n").utf8),
                             stderr: Data(),
                             timedOut: false),
        ])
        let service = DirectLoginService(executor: executor,
                                         knownHostsURL: knownHosts,
                                         hostKeyConfirmer: { _ in false })
        let machine = makeMachine()

        let identities = try await service.pendingHostIdentities(machine)
        XCTAssertEqual(identities.count, 1, "未知主机应返回待确认指纹")
        XCTAssertEqual(identities.first?.keyType, "ssh-ed25519")
        XCTAssertTrue(identities.first?.fingerprint.hasPrefix("SHA256:") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: knownHosts.path),
                       "确认前不得写入 known_hosts")

        try service.trustHosts(identities)
        let stored = try String(contentsOf: knownHosts, encoding: .utf8)
        XCTAssertTrue(stored.contains(keyLine), "确认后应写入应用自有 known_hosts")

        let again = try await service.pendingHostIdentities(machine)
        XCTAssertTrue(again.isEmpty, "已信任主机不应再次扫描")
        XCTAssertEqual(executor.invocations.count, 1, "第二次不应再调用 ssh-keyscan")
    }
}
