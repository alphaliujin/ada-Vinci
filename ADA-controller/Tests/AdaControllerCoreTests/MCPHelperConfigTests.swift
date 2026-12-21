// MCPHelperConfigTests.swift
// MCPHelperConfig 的契约测试。
//
// 覆盖 ada-mcp helper 配置的加载与校验：
// - 合法配置从临时文件加载（含 0600 权限文件）并能无损取回三个字段；
// - clientToken 缺失或为空白时拒绝；
// - relayURL 协议/主机名非法时拒绝，合法协议（http/https/ws/wss）通过；
// - machines 逐项去首尾空白后非空且不重复，加载结果按规范化后的值返回；
// - 配置文件不存在抛 .missing（helper CLI 据此退出码 2），
//   目录/不可读抛 .unreadable，JSON 或字段非法抛 .invalid。
//
// 说明：helper 可执行文件本身的参数解析与退出码无法在单元测试进程中
// 覆盖（需要 spawn 子进程），这里只验证配置类型层的契约；
// CLI 行为由任务报告中的手工冒烟测试验证。

import Foundation
import XCTest
@testable import AdaControllerCore

final class MCPHelperConfigTests: XCTestCase {

    // MARK: - 测试支撑

    /// 把 JSON 文本写入临时目录下的 helper 配置文件（0600），返回其 URL。
    private func writeHelperConfig(_ json: String, in directory: URL,
                                   name: String = "helper.json") throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(json.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                              ofItemAtPath: url.path)
        return url
    }

    /// 在独立的临时目录内执行测试主体，结束后清理。
    private func withTempDir(_ body: (URL) throws -> Void) throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(dir)
    }

    /// 断言 load 抛出 MCPHelperConfigError.invalid，且消息包含指定关键词。
    private func assertInvalid(_ url: URL, containing keyword: String,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try MCPHelperConfig.load(from: url),
                             file: file, line: line) { error in
            guard case .invalid(let message)? = error as? MCPHelperConfigError else {
                return XCTFail("期望 MCPHelperConfigError.invalid，实际：\(error)",
                               file: file, line: line)
            }
            XCTAssertTrue(message.contains(keyword),
                          "错误消息应包含「\(keyword)」：\(message)",
                          file: file, line: line)
        }
    }

    // MARK: - 既有测试名（任务简报约定）

    /// 合法配置的完整往返：字段无损、JSON 键名固定为约定三项。
    func testHelperConfigRoundTrip() throws {
        try withTempDir { dir in
            let config = MCPHelperConfig(relayURL: "wss://relay.example:8443/ada",
                                         clientToken: "client-token-abc",
                                         machines: ["win-pc", "mac-mini"])
            let url = dir.appendingPathComponent("helper.json")
            try JSONEncoder().encode(config).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                  ofItemAtPath: url.path)

            let loaded = try MCPHelperConfig.load(from: url)
            XCTAssertEqual(loaded, config)
            XCTAssertEqual(loaded.relayURL, "wss://relay.example:8443/ada")
            XCTAssertEqual(loaded.clientToken, "client-token-abc")
            XCTAssertEqual(loaded.machines, ["win-pc", "mac-mini"])
            XCTAssertEqual(loaded.machineTokenHashes, [])

            // 键名与 Task 8 的 MCPConfigBuilder.helperConfig 输出保持一致。
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
            let json = try XCTUnwrap(object as? [String: Any],
                                     "helper 配置应为 JSON 对象")
            XCTAssertEqual(Set(json.keys),
                           ["relayURL", "clientToken", "machines", "machineTokenHashes"],
                           "helper 配置字段必须恰为 relayURL/clientToken/machines/machineTokenHashes")
        }
    }

    /// 旧配置（无 machineTokenHashes）加载为空数组；带字段时无损往返。
    func testMachineTokenHashesRoundTrip() throws {
        try withTempDir { dir in
            let old = """
            {"relayURL":"wss://relay.example","clientToken":"tok-123456","machines":["win-pc"]}
            """
            let oldURL = try writeHelperConfig(old, in: dir, name: "old.json")
            XCTAssertEqual(try MCPHelperConfig.load(from: oldURL).machineTokenHashes, [])

            let hashes = [String(repeating: "a", count: 64), String(repeating: "b", count: 64)]
            let config = MCPHelperConfig(relayURL: "wss://relay.example",
                                         clientToken: "tok-123456",
                                         machines: ["win-pc"],
                                         machineTokenHashes: hashes)
            let url = try writeHelperConfig(
                String(data: try JSONEncoder().encode(config), encoding: .utf8)!,
                in: dir, name: "new.json")
            XCTAssertEqual(try MCPHelperConfig.load(from: url), config)
        }
    }

    /// 缺失 / 空白 clientToken 一律拒绝（消息指明 clientToken，且不回显值）。
    func testMissingTokenRejected() throws {
        try withTempDir { dir in
            for token in ["", "   "] {
                let json = """
                {"relayURL":"wss://relay.example","clientToken":"\(token)","machines":["win-pc"]}
                """
                let url = try writeHelperConfig(json, in: dir)
                assertInvalid(url, containing: "clientToken")
            }

            // 换行/制表符等空白（JSON 中以转义形式出现，解码后被 trim 为空）。
            let escapedWhitespace = """
            {"relayURL":"wss://relay.example","clientToken":"\\n\\t ","machines":["win-pc"]}
            """
            assertInvalid(try writeHelperConfig(escapedWhitespace, in: dir),
                          containing: "clientToken")

            // 字段整体缺失导致 Codable 解码失败，同样映射为 .invalid（中文消息）。
            let missingKey = #"{"relayURL":"wss://relay.example","machines":["win-pc"]}"#
            assertInvalid(try writeHelperConfig(missingKey, in: dir), containing: "解析失败")
        }
    }

    /// 配置文件参数缺失（路径不存在）时 load 抛 .missing —— helper CLI 把
    /// 参数缺失与配置缺失统一映射为退出码 2。这里只做配置类型层验证。
    func testMissingConfigArgumentIsError() throws {
        try withTempDir { dir in
            let missingURL = dir.appendingPathComponent("does-not-exist.json")
            XCTAssertThrowsError(try MCPHelperConfig.load(from: missingURL)) { error in
                guard case .missing(let url)? = error as? MCPHelperConfigError else {
                    return XCTFail("期望 MCPHelperConfigError.missing，实际：\(error)")
                }
                XCTAssertEqual(url, missingURL)
            }

            // 存在但无法作为文件读取（目录）→ .unreadable。
            XCTAssertThrowsError(try MCPHelperConfig.load(from: dir)) { error in
                guard case .unreadable(let url)? = error as? MCPHelperConfigError else {
                    return XCTFail("期望 MCPHelperConfigError.unreadable，实际：\(error)")
                }
                XCTAssertEqual(url, dir)
            }

            // 内容不是 JSON → .invalid。
            assertInvalid(try writeHelperConfig("not-json", in: dir), containing: "解析失败")
        }
    }

    // MARK: - 补充校验用例

    /// relayURL 必须是 http/https/ws/wss 且带非空主机名；合法的四种协议均通过。
    func testInvalidRelayURLRejected() throws {
        try withTempDir { dir in
            for badURL in ["ftp://relay.example", "wss://", "", "relay.example", "   ",
                           "http://relay.example", "ws://relay.example"] {
                let json = """
                {"relayURL":"\(badURL)","clientToken":"token","machines":[]}
                """
                assertInvalid(try writeHelperConfig(json, in: dir), containing: "relayURL")
            }

            for goodURL in ["wss://relay.example", "https://relay.example:8443/path",
                            "ws://127.0.0.1:8080", "http://127.0.0.1:8080"] {
                let json = """
                {"relayURL":"\(goodURL)","clientToken":"token","machines":[]}
                """
                let url = try writeHelperConfig(json, in: dir)
                XCTAssertNoThrow(try MCPHelperConfig.load(from: url),
                                 "relayURL「\(goodURL)」应通过校验")
            }
        }
    }

    /// machines 逐项去空白后必须非空且唯一；加载结果返回规范化后的机器名。
    func testDuplicateOrEmptyMachinesRejected() throws {
        try withTempDir { dir in
            let duplicate = """
            {"relayURL":"wss://relay.example","clientToken":"token","machines":["win-pc"," win-pc "]}
            """
            assertInvalid(try writeHelperConfig(duplicate, in: dir), containing: "重复")

            for machines in [#"["win-pc","   "]"#, #"[""]"#, #"["  "]"#] {
                let json = """
                {"relayURL":"wss://relay.example","clientToken":"token","machines":\(machines)}
                """
                assertInvalid(try writeHelperConfig(json, in: dir), containing: "machines")
            }

            // 规范化：首尾空白被去除；空清单允许（与 AppConfig 的机器清单语义一致，
            // 用户尚未配置被控机器时 helper 仍应能启动）。
            let trimmed = """
            {"relayURL":"wss://relay.example","clientToken":" token ","machines":[" win-pc "]}
            """
            let loaded = try MCPHelperConfig.load(from: try writeHelperConfig(trimmed, in: dir))
            XCTAssertEqual(loaded.machines, ["win-pc"])
            XCTAssertEqual(loaded.clientToken, "token")

            let empty = """
            {"relayURL":"wss://relay.example","clientToken":"token","machines":[]}
            """
            XCTAssertNoThrow(try MCPHelperConfig.load(from: try writeHelperConfig(empty, in: dir)))
        }
    }

    // MARK: - 直连配置

    func testDirectOnlyConfigAllowsEmptyRelayCredentials() throws {
        try withTempDir { dir in
            let id = UUID()
            let json = """
            {"relayURL":"","clientToken":"","machines":[],
             "directMachines":[{"id":"\(id.uuidString)","name":" vps "}],
             "approvalSocket":"/tmp/ada-approval.sock"}
            """
            let loaded = try MCPHelperConfig.load(from: try writeHelperConfig(json, in: dir))
            XCTAssertEqual(loaded.machines, [])
            XCTAssertEqual(loaded.directMachines, [HelperDirectMachine(id: id, name: "vps")])
            XCTAssertEqual(loaded.approvalSocket, "/tmp/ada-approval.sock")
        }
    }

    func testDirectMachinesRequireApprovalSocket() throws {
        try withTempDir { dir in
            let id = UUID()
            let json = """
            {"relayURL":"","clientToken":"","machines":[],
             "directMachines":[{"id":"\(id.uuidString)","name":"vps"}]}
            """
            assertInvalid(try writeHelperConfig(json, in: dir), containing: "approvalSocket")
        }
    }

    func testDirectMachineNameCollisionWithRelayRejected() throws {
        try withTempDir { dir in
            let id = UUID()
            let json = """
            {"relayURL":"wss://relay.example","clientToken":"token","machines":["win-pc"],
             "directMachines":[{"id":"\(id.uuidString)","name":" win-pc "}],
             "approvalSocket":"/tmp/a.sock"}
            """
            assertInvalid(try writeHelperConfig(json, in: dir), containing: "重复")
        }
    }

    func testDirectMachineHostIsNormalizedAndUsedAsAlias() throws {
        try withTempDir { dir in
            let id = UUID()
            let json = """
            {"relayURL":"","clientToken":"","machines":[],
             "directMachines":[{"id":"\(id.uuidString)","name":" vps ","host":" 10.1.1.9 "}],
             "approvalSocket":"/tmp/ada-approval.sock"}
            """
            let loaded = try MCPHelperConfig.load(from: try writeHelperConfig(json, in: dir))
            XCTAssertEqual(loaded.directMachines,
                           [HelperDirectMachine(id: id, name: "vps", host: "10.1.1.9")])

            let blank = """
            {"relayURL":"","clientToken":"","machines":[],
             "directMachines":[{"id":"\(id.uuidString)","name":"vps","host":"  "}],
             "approvalSocket":"/tmp/ada-approval.sock"}
            """
            let blankLoaded = try MCPHelperConfig.load(
                from: try writeHelperConfig(blank, in: dir, name: "blank.json"))
            XCTAssertEqual(blankLoaded.directMachines,
                           [HelperDirectMachine(id: id, name: "vps", host: nil)])
        }
    }

    func testDirectConfigEncodingHasNoCredentialFields() throws {
        let id = UUID()
        let config = MCPHelperConfig(relayURL: "", clientToken: "", machines: [],
                                     directMachines: [HelperDirectMachine(id: id, name: "vps")],
                                     approvalSocket: "/tmp/a.sock")
        let data = try JSONEncoder().encode(config)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(object["password"], "helper 配置不得包含密码")
        XCTAssertNil(object["secret"], "helper 配置不得包含凭据")
        let direct = try XCTUnwrap((object["directMachines"] as? [Any])?.first as? [String: Any])
        XCTAssertEqual(Set(direct.keys), ["id", "name"],
                       "直连条目只含身份，不含密码/私钥")
    }

    // MARK: - requireRelayApproval

    func testRequireRelayApprovalDefaultsFalseAndEncodesOnlyWhenTrue() throws {
        try withTempDir { dir in
            let plain = MCPHelperConfig(relayURL: "wss://relay.example",
                                        clientToken: "tok",
                                        machines: ["win-pc"])
            XCTAssertFalse(plain.requireRelayApproval)
            let plainData = try JSONEncoder().encode(plain)
            let plainObject = try XCTUnwrap(
                JSONSerialization.jsonObject(with: plainData) as? [String: Any])
            XCTAssertNil(plainObject["requireRelayApproval"],
                         "默认 false 不应写出该键（保持旧配置形状）")

            let flagged = MCPHelperConfig(relayURL: "wss://relay.example",
                                          clientToken: "tok",
                                          machines: ["win-pc"],
                                          approvalSocket: "/tmp/s.sock",
                                          requireRelayApproval: true)
            let data = try JSONEncoder().encode(flagged)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(object["requireRelayApproval"] as? Bool, true)
            let url = dir.appendingPathComponent("flagged.json")
            try data.write(to: url)
            let loaded = try MCPHelperConfig.load(from: url)
            XCTAssertTrue(loaded.requireRelayApproval)
            XCTAssertEqual(loaded.approvalSocket, "/tmp/s.sock")
        }
    }

    func testMachineAliasesRoundTripAndNormalization() throws {
        try withTempDir { dir in
            let config = MCPHelperConfig(relayURL: "wss://relay.example",
                                         clientToken: "tok-123456",
                                         machines: ["CDG-S"],
                                         machineAliases: ["CDG-S": "CDG 融合-S"])
            let url = dir.appendingPathComponent("alias.json")
            try JSONEncoder().encode(config).write(to: url)
            XCTAssertEqual(try MCPHelperConfig.load(from: url), config)

            let spaced = """
            {"relayURL":"wss://relay.example","clientToken":"tok-123456",
             "machines":["CDG-S"],
             "machineAliases":{" CDG-S ":" CDG 融合-S ","empty":"  ","blankkey":""}}
            """
            let loaded = try MCPHelperConfig.load(
                from: try writeHelperConfig(spaced, in: dir, name: "spaced.json"))
            XCTAssertEqual(loaded.machineAliases, ["CDG-S": "CDG 融合-S"],
                           "别名应去除首尾空白并丢弃空项")

            let plain = MCPHelperConfig(relayURL: "wss://relay.example",
                                        clientToken: "tok-123456",
                                        machines: ["CDG-S"])
            let object = try XCTUnwrap(
                JSONSerialization.jsonObject(with: try JSONEncoder().encode(plain))
                    as? [String: Any])
            XCTAssertNil(object["machineAliases"], "空别名表不应写出该键")
        }
    }

    func testRequireRelayApprovalRequiresApprovalSocket() throws {
        try withTempDir { dir in
            let json = """
            {"relayURL":"wss://relay.example","clientToken":"tok","machines":["win-pc"],"requireRelayApproval":true}
            """
            let url = try writeHelperConfig(json, in: dir)
            assertInvalid(url, containing: "approvalSocket")
        }
    }

}
