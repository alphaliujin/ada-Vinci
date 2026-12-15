// ConfigStoreTests.swift
// ConfigStore / AppConfig / AppPaths 的契约测试。
//
// 覆盖：
// - 配置缺失时 load() 抛 ConfigError.missing，loadOrDefault() 返回默认配置；
// - save() 落盘 0600、目录 0700，且可无损往返读取；
// - 部分 JSON 走 decodeIfPresent 补齐默认值；
// - relayURL、机器清单、effort、workspacePath 的校验规则；
// - 配置文件权限过宽（组/其他用户可访问）时拒绝加载。
//
// 每个用例通过 withTempSupport 把 ADA_CONTROLLER_SUPPORT 指向临时目录，
// 保证不会触碰真实的用户配置目录。

import Foundation
import XCTest
@testable import AdaControllerCore

final class ConfigStoreTests: XCTestCase {

    // MARK: - 测试支撑

    /// 读取文件/目录的 POSIX 权限位（例如 0o600）。
    private func posixPermissions(of url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
    }

    /// 在临时 support 目录内执行测试主体，结束后清理临时目录。
    private func withTempSupport(_ body: (URL) throws -> Void) throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try withSupportOverride(dir) {
            try body(dir)
        }
    }

    // MARK: - 缺失与默认值

    func testMissingConfigSurfacesMissingAndLoadOrDefaultReturnsDefault() throws {
        try withTempSupport { _ in
            let store = ConfigStore(url: AppPaths.configURL)

            XCTAssertThrowsError(try store.load()) { error in
                guard let configError = error as? ConfigError,
                      case .missing(let url) = configError else {
                    return XCTFail("期望 ConfigError.missing，实际：\(error)")
                }
                XCTAssertEqual(url, AppPaths.configURL)
            }

            let config = try store.loadOrDefault()
            XCTAssertEqual(config.relayURL, "wss://relay.zaowu.team")
            XCTAssertEqual(config.machines, [])
            XCTAssertNil(config.claudeBinaryPath)
            XCTAssertNil(config.model)
            XCTAssertNil(config.effort)
            XCTAssertNil(config.agent)
            XCTAssertEqual(config.permissionMode, .bypass)
            XCTAssertFalse(config.remoteToolsRequireApproval)
            XCTAssertEqual(config.environment, [:])
            XCTAssertNil(config.customSystemPrompt)
            XCTAssertTrue(config.inheritUserSettings)
            XCTAssertNil(config.workspacePath)
        }
    }

    // MARK: - 保存 / 加载 / 权限

    func testSaveLoadRoundTripAnd0600Permissions() throws {
        try withTempSupport { _ in
            let store = ConfigStore(url: AppPaths.configURL)
            let config = AppConfig(
                relayURL: "wss://relay.example:8443/ada",
                machines: ["win-pc", "mac-mini"],
                claudeBinaryPath: "/usr/local/bin/claude",
                model: "sonnet",
                effort: "high",
                agent: "codebase-memory",
                permissionMode: .acceptEdits,
                remoteToolsRequireApproval: true,
                // 环境变量的「值」不落盘（设计文档 §6.8），往返只比较键；
                // 值的持久化语义见 testEnvironmentValuesNotPersistedOnlyKeys。
                environment: ["ANTHROPIC_BASE_URL": ""],
                customSystemPrompt: "只回答与设备管理相关的问题。",
                inheritUserSettings: false,
                workspacePath: "/tmp/ada-workspace"
            )
            try store.save(config)

            XCTAssertEqual(try posixPermissions(of: AppPaths.supportDirectory) & 0o777, 0o700,
                           "support 目录权限应为 0700")
            XCTAssertEqual(try posixPermissions(of: AppPaths.configURL) & 0o777, 0o600,
                           "配置文件权限应为 0600")

            let loaded = try store.load()
            XCTAssertEqual(loaded, config)
        }
    }

    func testEnvironmentValuesNotPersistedOnlyKeys() throws {
        try withTempSupport { _ in
            let store = ConfigStore(url: AppPaths.configURL)
            let config = AppConfig(environment: [
                "ANTHROPIC_AUTH_TOKEN": "super-secret-value",
                "ANTHROPIC_BASE_URL": "https://gateway.example",
            ])
            try store.save(config)

            // 设计文档 §6.8：键名存 config，值绝不写入 config.json。
            let fileText = try String(contentsOf: AppPaths.configURL, encoding: .utf8)
            XCTAssertFalse(fileText.contains("super-secret-value"),
                           "环境变量的值绝不能出现在 config.json 中")
            XCTAssertFalse(fileText.contains("gateway.example"),
                           "环境变量的值绝不能出现在 config.json 中")

            let object = try JSONSerialization.jsonObject(with: Data(fileText.utf8))
            let json = try XCTUnwrap(object as? [String: Any],
                                     "config.json 应为 JSON 对象")
            XCTAssertEqual(json["environmentKeys"] as? [String],
                           ["ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL"],
                           "应只写入排序后的 environmentKeys 键名")
            XCTAssertNil(json["environment"], "不得写入 environment 对象或任何值")

            // 重新加载时保留键名，值一律为空串，运行期再由 Keychain 注入。
            let loaded = try store.load()
            XCTAssertEqual(loaded.environment,
                           ["ANTHROPIC_AUTH_TOKEN": "", "ANTHROPIC_BASE_URL": ""])
        }
    }

    func testGroupWorldAccessibleConfigRejected() throws {
        try withTempSupport { _ in
            let store = ConfigStore(url: AppPaths.configURL)
            try store.save(AppConfig())
            // 模拟历史遗留或人为修改导致的过宽权限（0644，组/其他用户可读）。
            try FileManager.default.setAttributes([.posixPermissions: 0o644],
                                                  ofItemAtPath: AppPaths.configURL.path)

            XCTAssertThrowsError(try store.load()) { error in
                guard let configError = error as? ConfigError,
                      case .invalid(let message) = configError else {
                    return XCTFail("权限过宽的配置应抛出 ConfigError.invalid，实际：\(error)")
                }
                XCTAssertTrue(message.contains("chmod 600"),
                              "错误信息应包含 chmod 600 修复提示：\(message)")
            }

            // loadOrDefault 只兜底 .missing，权限错误必须上抛，不能被默认值掩盖。
            XCTAssertThrowsError(try store.loadOrDefault())
        }
    }

    // MARK: - 部分 JSON 与默认值

    func testPartialJSONUsesDefaults() throws {
        try withTempSupport { _ in
            let store = ConfigStore(url: AppPaths.configURL)
            let json = #"{"relayURL":"wss://relay.example"}"#
            try Data(json.utf8).write(to: AppPaths.configURL)
            // 手写文件的默认权限通常是 0644，先收紧到 0600 才能通过加载前的权限检查。
            try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                  ofItemAtPath: AppPaths.configURL.path)

            let config = try store.load()
            XCTAssertEqual(config.relayURL, "wss://relay.example")
            XCTAssertEqual(config.machines, [])
            XCTAssertNil(config.claudeBinaryPath)
            XCTAssertNil(config.model)
            XCTAssertNil(config.effort)
            XCTAssertNil(config.agent)
            XCTAssertEqual(config.permissionMode, .bypass)
            XCTAssertFalse(config.remoteToolsRequireApproval)
            XCTAssertEqual(config.environment, [:])
            XCTAssertNil(config.customSystemPrompt)
            XCTAssertTrue(config.inheritUserSettings)
            XCTAssertNil(config.workspacePath)
        }
    }

    // MARK: - 校验规则

    func testInvalidRelayURLRejected() throws {
        try withTempSupport { _ in
            for badURL in ["ftp://relay.example", "wss://", "", "relay.example", "   ",
                           "ws://relay.example", "http://relay.example",
                           "ws://192.168.1.5:8080"] {
                XCTAssertThrowsError(try ConfigStore.validate(AppConfig(relayURL: badURL))) { error in
                    guard let configError = error as? ConfigError,
                          case .invalid(let message) = configError else {
                        return XCTFail("relayURL「\(badURL)」应抛出 ConfigError.invalid，实际：\(error)")
                    }
                    XCTAssertTrue(message.contains("relayURL"),
                                  "错误信息应指明 relayURL：\(message)")
                }
            }

            // 明文 ws/http 仅回环地址可用；远程地址必须 wss/https。
            for goodURL in ["wss://relay.example", "https://relay.example:8443/path",
                            "ws://127.0.0.1:8080", "http://127.0.0.1:8080",
                            "ws://localhost:3000", "ws://[::1]:8080"] {
                XCTAssertNoThrow(try ConfigStore.validate(AppConfig(relayURL: goodURL)),
                                 "relayURL「\(goodURL)」应通过校验")
            }

            // save() 必须先校验：非法配置不能落盘。
            let store = ConfigStore(url: AppPaths.configURL)
            XCTAssertThrowsError(try store.save(AppConfig(relayURL: "ftp://relay.example")))
            XCTAssertFalse(FileManager.default.fileExists(atPath: AppPaths.configURL.path))
        }
    }

    func testLoopbackHostClassification() {
        XCTAssertTrue(ConfigStore.isLoopbackHost("localhost"))
        XCTAssertTrue(ConfigStore.isLoopbackHost("LOCALHOST"))
        XCTAssertTrue(ConfigStore.isLoopbackHost("127.0.0.1"))
        XCTAssertTrue(ConfigStore.isLoopbackHost("[::1]"))
        XCTAssertFalse(ConfigStore.isLoopbackHost("relay.example"))
        XCTAssertFalse(ConfigStore.isLoopbackHost("128.0.0.1"))
    }

    func testDuplicateOrEmptyMachinesRejected() throws {
        try withTempSupport { _ in
            XCTAssertThrowsError(try ConfigStore.validate(
                AppConfig(machines: ["win-pc", " win-pc "]))) { error in
                guard let configError = error as? ConfigError,
                      case .invalid(let message) = configError else {
                    return XCTFail("重复机器名应抛出 ConfigError.invalid，实际：\(error)")
                }
                XCTAssertTrue(message.contains("重复"),
                              "错误信息应说明重复：\(message)")
            }

            for machines in [["win-pc", "   "], [""], ["  "]] {
                XCTAssertThrowsError(try ConfigStore.validate(AppConfig(machines: machines)),
                                     "含空白项的机器清单 \(machines) 应被拒绝")
            }

            XCTAssertNoThrow(try ConfigStore.validate(AppConfig(machines: ["win-pc", "mac-mini"])))
        }
    }

    func testInvalidEffortRejected() throws {
        try withTempSupport { _ in
            XCTAssertThrowsError(try ConfigStore.validate(AppConfig(effort: "turbo"))) { error in
                guard let configError = error as? ConfigError,
                      case .invalid(let message) = configError else {
                    return XCTFail("非法 effort 应抛出 ConfigError.invalid，实际：\(error)")
                }
                XCTAssertTrue(message.contains("effort"),
                              "错误信息应指明 effort：\(message)")
            }

            XCTAssertNoThrow(try ConfigStore.validate(AppConfig(effort: nil)))
            for effort in ["low", "medium", "high", "xhigh", "max"] {
                XCTAssertNoThrow(try ConfigStore.validate(AppConfig(effort: effort)),
                                 "effort「\(effort)」应通过校验")
            }
        }
    }

    func testEmptyWorkspacePathRejected() throws {
        try withTempSupport { _ in
            XCTAssertThrowsError(try ConfigStore.validate(AppConfig(workspacePath: "   "))) { error in
                guard let configError = error as? ConfigError,
                      case .invalid(let message) = configError else {
                    return XCTFail("空白 workspacePath 应抛出 ConfigError.invalid，实际：\(error)")
                }
                XCTAssertTrue(message.contains("workspacePath"),
                              "错误信息应指明 workspacePath：\(message)")
            }

            XCTAssertNoThrow(try ConfigStore.validate(AppConfig(workspacePath: nil)))
            XCTAssertNoThrow(try ConfigStore.validate(AppConfig(workspacePath: "/tmp/ada")))
        }
    }

    func testSessionLogPathValidationAndRoundTrip() throws {
        try withTempSupport { _ in
            let store = ConfigStore(url: AppPaths.configURL)
            let config = AppConfig(sessionLogPath: "~/ADA-logs")
            try store.save(config)
            XCTAssertEqual(try store.load().sessionLogPath, "~/ADA-logs")
            XCTAssertNoThrow(try ConfigStore.validate(AppConfig(sessionLogPath: nil)))
            XCTAssertNoThrow(try ConfigStore.validate(AppConfig(sessionLogPath: "/tmp/logs")))

            for bad in ["   ", "relative/logs", "/tmp/logs\nnext"] {
                XCTAssertThrowsError(try ConfigStore.validate(
                    AppConfig(sessionLogPath: bad))) { error in
                    guard case .invalid(let message)? = error as? ConfigError else {
                        return XCTFail("非法 sessionLogPath 应抛出 invalid，实际：\(error)")
                    }
                    XCTAssertTrue(message.contains("sessionLogPath"),
                                  "错误信息应指明 sessionLogPath：\(message)")
                }
            }
        }
    }

    func testMachineAliasesRoundTripAndValidation() throws {
        try withTempSupport { _ in
            let store = ConfigStore(url: AppPaths.configURL)
            let config = AppConfig(machineAliases: ["WIN（10.0.0.1）": "办公室 Windows"])
            try store.save(config)
            XCTAssertEqual(try store.load().machineAliases, ["WIN（10.0.0.1）": "办公室 Windows"])

            XCTAssertNoThrow(try ConfigStore.validate(AppConfig(machineAliases: [:])))
            for bad in [
                ["box": ""],
                ["box": String(repeating: "a", count: 65)],
                ["box": "别名\n换行"],
                ["  ": "别名"],
            ] {
                XCTAssertThrowsError(try ConfigStore.validate(
                    AppConfig(machineAliases: bad))) { error in
                    guard case .invalid(let message)? = error as? ConfigError else {
                        return XCTFail("非法 machineAliases 应抛出 invalid，实际：\(error)")
                    }
                    XCTAssertTrue(message.contains("machineAliases"), message)
                }
            }
        }
    }

    // MARK: - 直连机器

    func testLegacyConfigDecodesWithNoDirectMachines() throws {
        try withTempSupport { _ in
            let store = ConfigStore(url: AppPaths.configURL)
            let json = #"{"relayURL":"wss://relay.example","machines":["win-pc"]}"#
            try Data(json.utf8).write(to: AppPaths.configURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                  ofItemAtPath: AppPaths.configURL.path)

            let config = try store.load()
            XCTAssertEqual(config.directMachines, [],
                           "旧配置缺少 directMachines 时必须回落为空数组")
        }
    }

    func testDirectMachineRoundTripContainsNoCredential() throws {
        try withTempSupport { _ in
            let store = ConfigStore(url: AppPaths.configURL)
            let machine = DirectMachine(name: "vps-1", host: "203.0.113.7", port: 2222,
                                        user: "root", identityFile: "/tmp/key with space",
                                        usesPassword: true)
            let config = AppConfig(directMachines: [machine])
            try store.save(config)

            let fileText = try String(contentsOf: AppPaths.configURL, encoding: .utf8)
            let object = try JSONSerialization.jsonObject(with: Data(fileText.utf8))
            let json = try XCTUnwrap(object as? [String: Any])
            let stored = try XCTUnwrap((json["directMachines"] as? [Any])?.first as? [String: Any])
            XCTAssertNil(stored["password"], "config.json 不得包含密码字段")
            XCTAssertNil(stored["secret"], "config.json 不得包含凭据字段")
            XCTAssertEqual(Set(stored.keys),
                           ["id", "name", "host", "port", "user", "identityFile", "usesPassword"],
                           "直连机器只持久化非敏感字段")

            XCTAssertEqual(try store.load().directMachines, [machine])
        }
    }

    func testRejectsDuplicateIDOrNameAcrossTransports() throws {
        let id = UUID()
        let first = DirectMachine(id: id, name: "vps-1", host: "host-a")
        let sameID = DirectMachine(id: id, name: "vps-2", host: "host-b")
        XCTAssertThrowsError(try ConfigStore.validate(
            AppConfig(directMachines: [first, sameID]))) { error in
            guard case .invalid(let message)? = error as? ConfigError else {
                return XCTFail("重复 UUID 应抛出 ConfigError.invalid，实际：\(error)")
            }
            XCTAssertTrue(message.contains("UUID"), "错误信息应指明 UUID：\(message)")
        }

        let duplicateName = DirectMachine(name: " win-pc ", host: "host-b")
        XCTAssertThrowsError(try ConfigStore.validate(
            AppConfig(machines: ["win-pc"], directMachines: [duplicateName]))) { error in
            guard case .invalid(let message)? = error as? ConfigError else {
                return XCTFail("跨传输重名应抛出 ConfigError.invalid，实际：\(error)")
            }
            XCTAssertTrue(message.contains("重复"), "错误信息应说明重复：\(message)")
        }

        XCTAssertNoThrow(try ConfigStore.validate(AppConfig(
            machines: ["win-pc"],
            directMachines: [DirectMachine(name: "vps-1", host: "host-a")])))
    }

    func testPortBounds() throws {
        for port in [1, 22, 65535] {
            XCTAssertNoThrow(try ConfigStore.validate(AppConfig(
                directMachines: [DirectMachine(name: "vps-\(port)", host: "host", port: port)])),
                "端口 \(port) 应通过校验")
        }
        for port in [0, -1, 65536] {
            XCTAssertThrowsError(try ConfigStore.validate(AppConfig(
                directMachines: [DirectMachine(name: "vps", host: "host", port: port)])),
                "端口 \(port) 应被拒绝")
        }
    }

    func testDirectMachineRejectsOptionLikeHostAndControlCharacters() throws {
        for badMachine in [
            DirectMachine(name: "vps", host: "-oProxyCommand=bad"),
            DirectMachine(name: "vps", host: "host\nname"),
            DirectMachine(name: "vps", host: "host", user: "-oX"),
            DirectMachine(name: "vps", host: "host", user: "user\ttab"),
            DirectMachine(name: "vps", host: "host", identityFile: "key\npath"),
        ] {
            XCTAssertThrowsError(try ConfigStore.validate(AppConfig(directMachines: [badMachine])),
                                 "非法直连输入应被拒绝：\(badMachine)")
        }

        XCTAssertNoThrow(try ConfigStore.validate(AppConfig(directMachines: [
            DirectMachine(name: "v6", host: "::1", user: "root"),
            DirectMachine(name: "v4", host: "203.0.113.7", user: "deploy",
                          identityFile: "/Users/me/Library/Application Support/key"),
        ])))
    }
}
