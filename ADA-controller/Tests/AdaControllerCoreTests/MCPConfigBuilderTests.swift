// MCPConfigBuilderTests.swift
// MCPConfigBuilder 的契约测试。
//
// 覆盖：
// - mcpConfig 输出的 JSON 形状：仅含 mcpServers.ada，command 为 helper 路径，
//   args 恰为 ["--config", helperConfigPath]；
// - helperConfig 的键名恰为 relayURL/clientToken/machines，且可被
//   MCPHelperConfig.load 无损加载（与 Task 7 的下载契约一致）；
// - writeMCPConfig / writeHelperConfig：父目录 0700、文件 0600、
//   内容与对应 *Config 方法的返回值一致；
// - 空白 helperPath / helperConfigPath / clientToken 抛 MCPConfigBuilderError
//   （消息为中文，且绝不回显 token 值）。

import Foundation
import XCTest
@testable import AdaControllerCore

final class MCPConfigBuilderTests: XCTestCase {

    // MARK: - 测试支撑

    /// 把 Data 解析为 JSON 对象并断言其为字典。
    private func jsonObject(_ data: Data,
                            file: StaticString = #filePath,
                            line: UInt = #line) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: data)
        return try XCTUnwrap(object as? [String: Any],
                             "输出应为 JSON 对象", file: file, line: line)
    }

    /// 把 JSON 数据规范化为键序排定的紧凑 JSON，便于做与键序无关的深比较。
    private func canonicalJSON(_ data: Data) throws -> Data {
        let object = try JSONSerialization.jsonObject(with: data)
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// 读取文件权限位（与 0o777 相与后的值）。
    private func posixMode(of url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    /// 在独立的临时目录内执行测试主体，结束后清理。
    private func withTempDir(_ body: (URL) throws -> Void) throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(dir)
    }

    // MARK: - mcpConfig JSON 形状

    /// mcpConfig 恰为 {"mcpServers":{"ada":{"command":...,"args":[...]}}}：
    /// 顶层与 ada 对象都没有多余字段。
    func testMCPConfigJSONShape() throws {
        let helperPath = "/Applications/ADA-controller.app/Contents/Helpers/ada-mcp"
        let helperConfigPath = "/tmp/ada/mcp/session.json"
        let data = try MCPConfigBuilder.mcpConfig(helperPath: helperPath,
                                                  helperConfigPath: helperConfigPath)
        let root = try jsonObject(data)
        XCTAssertEqual(Set(root.keys), ["mcpServers"], "顶层字段必须恰为 mcpServers")

        let servers = try XCTUnwrap(root["mcpServers"] as? [String: Any])
        XCTAssertEqual(Set(servers.keys), ["ada"], "MCP server 名必须恰为 ada")

        let ada = try XCTUnwrap(servers["ada"] as? [String: Any])
        XCTAssertEqual(Set(ada.keys), ["command", "args"], "ada server 字段必须恰为 command/args")
        XCTAssertEqual(ada["command"] as? String, helperPath)
        XCTAssertEqual(ada["args"] as? [String], ["--config", helperConfigPath])
    }

    /// 直连配置写入 helper：只含身份与审批通道，可被 MCPHelperConfig 载荷无损加载，
    /// 且不含密码/私钥。
    func testHelperConfigCarriesDirectIdentitiesWithoutCredential() throws {
        try withTempDir { dir in
            let id = UUID()
            let url = dir.appendingPathComponent("helper.json")
            try MCPConfigBuilder.writeHelperConfig(
                to: url,
                relayURL: "",
                clientToken: "",
                machines: [],
                directMachines: [HelperDirectMachine(id: id, name: "vps")],
                approvalSocket: "/tmp/ada-approval.sock")

            let text = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(text.contains("password"), "helper 配置不得包含密码字段")
            let loaded = try MCPHelperConfig.load(from: url)
            XCTAssertEqual(loaded.machines, [])
            XCTAssertEqual(loaded.directMachines, [HelperDirectMachine(id: id, name: "vps")])
            XCTAssertEqual(loaded.approvalSocket, "/tmp/ada-approval.sock")
        }
    }

    // MARK: - 本机会话的空配置
    /// 本机会话声明零个 MCP server；配合 --strict-mcp-config 时不加载任何 MCP。
    func testEmptyMCPConfigDeclaresNoServers() throws {
        let data = try MCPConfigBuilder.emptyMCPConfig()
        let root = try jsonObject(data)
        XCTAssertEqual(Set(root.keys), ["mcpServers"])
        let servers = try XCTUnwrap(root["mcpServers"] as? [String: Any])
        XCTAssertTrue(servers.isEmpty, "本机会话的 MCP 配置不得声明任何 server")
    }

    /// 空配置落盘同样收紧权限，且内容与 emptyMCPConfig 一致。
    func testWriteEmptyMCPConfigCreatesSecureFile() throws {
        try withTempDir { dir in
            let fileURL = dir.appendingPathComponent("nested/session.json")
            try MCPConfigBuilder.writeEmptyMCPConfig(to: fileURL)

            XCTAssertEqual(try posixMode(of: fileURL), 0o600)
            XCTAssertEqual(try posixMode(of: fileURL.deletingLastPathComponent()), 0o700)
            XCTAssertEqual(try canonicalJSON(Data(contentsOf: fileURL)),
                           try canonicalJSON(MCPConfigBuilder.emptyMCPConfig()))
        }
    }

    // MARK: - helperConfig JSON 形状

    /// helperConfig 的键名恰为 relayURL/clientToken/machines/machineTokenHashes，
    /// 且写入文件后可被 helper 的 MCPHelperConfig.load 无损加载。
    func testHelperConfigJSONShapeAndLoadable() throws {
        try withTempDir { dir in
            let relayURL = "wss://relay.example:8443/ada"
            let token = "client-token-abc"
            let machines = ["win-pc", "mac-mini"]
            let hashes = [String(repeating: "a", count: 64)]
            let data = try MCPConfigBuilder.helperConfig(relayURL: relayURL,
                                                         clientToken: token,
                                                         machines: machines,
                                                         machineTokenHashes: hashes)
            let json = try jsonObject(data)
            XCTAssertEqual(Set(json.keys),
                           ["relayURL", "clientToken", "machines", "machineTokenHashes"],
                           "helper 配置字段必须恰为 relayURL/clientToken/machines/machineTokenHashes")
            XCTAssertEqual(json["relayURL"] as? String, relayURL)
            XCTAssertEqual(json["clientToken"] as? String, token)
            XCTAssertEqual(json["machines"] as? [String], machines)
            XCTAssertEqual(json["machineTokenHashes"] as? [String], hashes)

            // 与 helper 侧的加载契约保持一致（Task 7）。
            let url = dir.appendingPathComponent("helper.json")
            try data.write(to: url)
            let loaded = try MCPHelperConfig.load(from: url)
            XCTAssertEqual(loaded.relayURL, relayURL)
            XCTAssertEqual(loaded.clientToken, token)
            XCTAssertEqual(loaded.machines, machines)
            XCTAssertEqual(loaded.machineTokenHashes, hashes)

            // 默认无哈希；空机器清单也可生成，运行时 helper 会拒绝所有远端调用。
            let emptyMachines = try MCPConfigBuilder.helperConfig(relayURL: relayURL,
                                                                  clientToken: token,
                                                                  machines: [])
            let emptyJSON = try jsonObject(emptyMachines)
            XCTAssertEqual(emptyJSON["machines"] as? [String], [])
            XCTAssertEqual(emptyJSON["machineTokenHashes"] as? [String], [])
        }
    }

    func testHelperConfigCarriesMachineAliases() throws {
        try withTempDir { dir in
            let data = try MCPConfigBuilder.helperConfig(
                relayURL: "wss://relay.example",
                clientToken: "client-token-abc",
                machines: ["CDG-S"],
                machineAliases: ["CDG-S": "CDG 融合-S"])
            let json = try jsonObject(data)
            XCTAssertEqual(json["machineAliases"] as? [String: String],
                           ["CDG-S": "CDG 融合-S"])

            let url = dir.appendingPathComponent("helper.json")
            try data.write(to: url)
            let loaded = try MCPHelperConfig.load(from: url)
            XCTAssertEqual(loaded.machineAliases, ["CDG-S": "CDG 融合-S"])
        }
    }

    // MARK: - 落盘权限

    /// writeMCPConfig：父目录 0700、文件 0600，内容与 mcpConfig 返回值一致。
    func testWriteMCPConfigCreatesSecureFile() throws {
        try withTempDir { dir in
            let fileURL = dir.appendingPathComponent("nested/mcp/session.json")
            let helperPath = "/tmp/Helpers/ada-mcp"
            let helperConfigPath = "/tmp/ada/mcp/helper.json"
            try MCPConfigBuilder.writeMCPConfig(to: fileURL,
                                                helperPath: helperPath,
                                                helperConfigPath: helperConfigPath)

            XCTAssertEqual(try posixMode(of: fileURL), 0o600, "MCP 配置文件必须为 0600")
            XCTAssertEqual(try posixMode(of: fileURL.deletingLastPathComponent()), 0o700,
                           "父目录必须为 0700")
            // 内容与 mcpConfig 的返回值语义一致（JSON 对象键序不属于契约，
            // 规范化键序后按 JSON 深比较）。
            let onDisk = try Data(contentsOf: fileURL)
            let expected = try MCPConfigBuilder.mcpConfig(helperPath: helperPath,
                                                          helperConfigPath: helperConfigPath)
            XCTAssertEqual(try canonicalJSON(onDisk), try canonicalJSON(expected),
                           "落盘内容应与 mcpConfig 输出一致")
        }
    }

    /// writeHelperConfig：父目录 0700、文件 0600，且文件可被 helper 加载。
    func testWriteHelperConfigCreatesSecureFile() throws {
        try withTempDir { dir in
            let fileURL = dir.appendingPathComponent("mcp/helper.json")
            let token = "client-token-secret"
            try MCPConfigBuilder.writeHelperConfig(to: fileURL,
                                                   relayURL: "wss://relay.example",
                                                   clientToken: token,
                                                   machines: ["win-pc"])

            XCTAssertEqual(try posixMode(of: fileURL), 0o600, "helper 配置文件必须为 0600")
            XCTAssertEqual(try posixMode(of: fileURL.deletingLastPathComponent()), 0o700,
                           "父目录必须为 0700")

            let loaded = try MCPHelperConfig.load(from: fileURL)
            XCTAssertEqual(loaded.clientToken, token)
            XCTAssertEqual(loaded.machines, ["win-pc"])
        }
    }

    // MARK: - 空值校验

    /// 空白 helperPath / helperConfigPath / clientToken 一律抛中文错误；
    /// token 的错误消息不得回显其值。
    func testEmptyInputsRejectedWithChineseErrors() throws {
        XCTAssertThrowsError(
            try MCPConfigBuilder.mcpConfig(helperPath: "   ", helperConfigPath: "/tmp/h.json")
        ) { error in
            guard let builderError = error as? MCPConfigBuilderError else {
                return XCTFail("期望 MCPConfigBuilderError，实际：\(error)")
            }
            XCTAssertEqual(builderError, .emptyHelperPath)
            XCTAssertTrue(builderError.errorDescription?.contains("helperPath") == true,
                          "错误消息应为中文并指明 helperPath：\(error)")
        }

        XCTAssertThrowsError(
            try MCPConfigBuilder.mcpConfig(helperPath: "/tmp/ada-mcp", helperConfigPath: "  ")
        ) { error in
            guard let builderError = error as? MCPConfigBuilderError else {
                return XCTFail("期望 MCPConfigBuilderError，实际：\(error)")
            }
            XCTAssertEqual(builderError, .emptyHelperConfigPath)
            XCTAssertTrue(builderError.errorDescription?.contains("helperConfigPath") == true,
                          "错误消息应为中文并指明 helperConfigPath：\(error)")
        }

        XCTAssertThrowsError(
            try MCPConfigBuilder.helperConfig(relayURL: "wss://relay.example",
                                              clientToken: "  \n\t ",
                                              machines: [])
        ) { error in
            guard let builderError = error as? MCPConfigBuilderError else {
                return XCTFail("期望 MCPConfigBuilderError，实际：\(error)")
            }
            XCTAssertEqual(builderError, .emptyClientToken)
            let message = builderError.errorDescription ?? ""
            XCTAssertTrue(message.contains("clientToken"),
                          "错误消息应为中文并指明 clientToken：\(message)")
            XCTAssertFalse(message.contains("  \n\t "), "错误消息不得回显 token 值")
        }

        // 写入方法同样先做空值校验，不会留下半成品文件。
        try withTempDir { dir in
            let fileURL = dir.appendingPathComponent("mcp/session.json")
            XCTAssertThrowsError(
                try MCPConfigBuilder.writeMCPConfig(to: fileURL,
                                                    helperPath: "",
                                                    helperConfigPath: "/tmp/h.json")
            )
            XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path),
                           "校验失败时不应写文件")
        }
    }

    func testHelperConfigWritesRequireRelayApproval() throws {
        let data = try MCPConfigBuilder.helperConfig(
            relayURL: "wss://relay.example",
            clientToken: "tok",
            machines: ["win-pc"],
            approvalSocket: "/tmp/s.sock",
            requireRelayApproval: true)
        let object = try jsonObject(data)
        XCTAssertEqual(object["requireRelayApproval"] as? Bool, true)
        let decoded = try JSONDecoder().decode(MCPHelperConfig.self, from: data)
        XCTAssertTrue(decoded.requireRelayApproval)
    }

}
