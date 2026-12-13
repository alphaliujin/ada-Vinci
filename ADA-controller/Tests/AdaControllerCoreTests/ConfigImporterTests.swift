// ConfigImporterTests.swift
// ConfigImporter / ImportedConfig 的契约测试。
//
// 覆盖：
// - AdaLocal config.json 的 relayURL、machines、clientToken 解析：
//   字符串字段去除首尾空白，机器数组中的非字符串项被忽略；
// - 字段缺失时对应输出为 nil/空，非法 JSON 或顶层非对象抛 .invalid；
// - 凭据文件只取 client_token（键区分大小写），忽略 admin_token、
//   机器 token 与无冒号的无键行，并按第一个冒号切分键值；
// - 文件缺失抛 .missing，错误消息为中文、包含路径且可操作；
// - 默认导入路径指向约定的 AdaLocal 与 ada-vinci 位置。
//
// 约定：所有用例只读写临时目录中的夹具文件，使用 dummy 值，
// 绝不读取真实用户配置，也不触碰真实钥匙串。

import Foundation
import XCTest
@testable import AdaControllerCore

final class ConfigImporterTests: XCTestCase {

    // MARK: - 测试支撑

    /// 在临时目录中写入文本夹具并执行测试主体，结束后清理目录。
    private func withTempFile(contents: String, _ body: (URL) throws -> Void) throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("fixture.txt", isDirectory: false)
        try Data(contents.utf8).write(to: url)
        try body(url)
    }

    /// 断言错误是 ConfigImporterError.invalid(url, reason)，并返回 reason 供进一步检查。
    private func assertInvalid(_ error: Error, url: URL,
                               file: StaticString = #filePath,
                               line: UInt = #line) -> String? {
        guard let importerError = error as? ConfigImporterError,
              case .invalid(let errorURL, let reason) = importerError else {
            XCTFail("期望 ConfigImporterError.invalid，实际：\(error)", file: file, line: line)
            return nil
        }
        XCTAssertEqual(errorURL, url, file: file, line: line)
        return reason
    }

    // MARK: - AdaLocal config.json

    func testImportAdaLocalConfig() throws {
        let fixture = """
        {
          "clientToken": "dummy-client-token",
          "relayURL": "  https://relay.example.test  ",
          "forwards": [{"listenPort": 3000, "machine": "win-pc"}],
          "machines": ["win-pc", 42, " imac ", null, "linux-server"]
        }
        """
        try withTempFile(contents: fixture) { url in
            let imported = try ConfigImporter.fromAdaLocal(url: url)
            XCTAssertEqual(imported.relayURL, "https://relay.example.test",
                           "relayURL 应去除首尾空白")
            // 非字符串项（42、null）被忽略；字符串项去除首尾空白。
            XCTAssertEqual(imported.machines, ["win-pc", "imac", "linux-server"])
            XCTAssertEqual(imported.clientToken, "dummy-client-token")
        }
    }

    func testImportAdaLocalMissingFieldsYieldNilAndEmpty() throws {
        try withTempFile(contents: #"{"machines":["win-pc"]}"#) { url in
            let imported = try ConfigImporter.fromAdaLocal(url: url)
            XCTAssertNil(imported.relayURL, "缺失的 relayURL 应为 nil")
            XCTAssertEqual(imported.machines, ["win-pc"])
            XCTAssertNil(imported.clientToken, "缺失的 clientToken 应为 nil")
            XCTAssertEqual(imported.machineTokens, [], "缺失的 machineTokens 应为空数组")
        }
    }

    func testImportAdaLocalConfigMachineTokens() throws {
        // machineTokens 与 machines 的处理方式一致：只保留字符串项并去除首尾空白；
        // token 是否合法由后续 Keychain 迁移（MachineTokenStore.importToken）校验。
        let fixture = """
        {
          "machineTokens": ["A-1111111111111111", 42, " A-2222222222222222 ", null]
        }
        """
        try withTempFile(contents: fixture) { url in
            let imported = try ConfigImporter.fromAdaLocal(url: url)
            XCTAssertEqual(imported.machineTokens,
                           ["A-1111111111111111", "A-2222222222222222"])
        }
    }

    func testImportAdaLocalMachineTokensNonArrayYieldsEmpty() throws {
        let fixture = """
        {"machineTokens": "A-1111111111111111"}
        """
        try withTempFile(contents: fixture) { url in
            let imported = try ConfigImporter.fromAdaLocal(url: url)
            XCTAssertEqual(imported.machineTokens, [], "类型不符时应退化为空数组")
        }
    }

    func testImportAdaLocalParseErrorNeverEchoesTokenValues() throws {
        // 解析失败的错误消息只能带文件路径与底层原因，不能回显文件里的 token 值。
        let secret = "A-super-secret-token-0123456789"
        let fixture = #"{"machineTokens": ["\#(secret)"]"#
        try withTempFile(contents: fixture) { url in
            XCTAssertThrowsError(try ConfigImporter.fromAdaLocal(url: url)) { error in
                let message = (error as? ConfigImporterError)?.message
                    ?? error.localizedDescription
                XCTAssertFalse(message.contains(secret),
                               "错误消息不得回显 token 值：\(message)")
            }
        }
    }

    func testImportAdaLocalMalformedJSONThrowsInvalid() throws {
        try withTempFile(contents: "not a json document") { url in
            XCTAssertThrowsError(try ConfigImporter.fromAdaLocal(url: url)) { error in
                guard let reason = self.assertInvalid(error, url: url) else { return }
                XCTAssertTrue(reason.contains("JSON"), "原因应说明 JSON 解析失败：\(reason)")
            }
        }
    }

    func testImportAdaLocalNonObjectJSONThrowsInvalid() throws {
        try withTempFile(contents: #"["win-pc","imac"]"#) { url in
            XCTAssertThrowsError(try ConfigImporter.fromAdaLocal(url: url)) { error in
                guard let reason = self.assertInvalid(error, url: url) else { return }
                XCTAssertTrue(reason.contains("JSON 对象"),
                              "原因应说明顶层必须是 JSON 对象：\(reason)")
            }
        }
    }

    // MARK: - 凭据文件

    func testImportCredentialsFileIgnoresAdminAndMachineTokens() throws {
        // 模拟真实文件：首行是不带冒号的机器标识行（47 字符），必须忽略；
        // 键大小写敏感：admin_token、机器 token 与全大写变体都不是 client_token。
        let fixture = """
        0123456789abcdef0123456789abcdef0123456789abcde
        client_token: dummy-client-token
        admin_token: dummy-admin-token
        win-pc_token: dummy-machine-token
        CLIENT_TOKEN: dummy-uppercase-token
        """
        try withTempFile(contents: fixture) { url in
            let imported = try ConfigImporter.fromCredentials(url: url)
            XCTAssertEqual(imported.clientToken, "dummy-client-token")
            XCTAssertNil(imported.relayURL, "凭据文件不提供 relay 地址")
            XCTAssertEqual(imported.machines, [], "凭据文件不提供机器清单")
        }
    }

    func testImportCredentialsTrimsAndSplitsOnFirstColon() throws {
        let fixture = """
          client_token  :   dummy-token:with:colons
        """
        try withTempFile(contents: fixture) { url in
            let imported = try ConfigImporter.fromCredentials(url: url)
            // 键去除首尾空白后精确匹配 client_token；值只按第一个冒号切分，
            // 其余冒号内容与首尾空白处理结果都应保留为值的一部分。
            XCTAssertEqual(imported.clientToken, "dummy-token:with:colons")
        }
    }

    func testImportCredentialsWithoutClientTokenReturnsNil() throws {
        let fixture = """
        unkeyed-line
        admin_token: dummy-admin-token
        """
        try withTempFile(contents: fixture) { url in
            let imported = try ConfigImporter.fromCredentials(url: url)
            XCTAssertNil(imported.clientToken, "没有 client_token 行时应返回 nil")
        }
    }

    func testImportCredentialsAcceptsEqualsSeparatorAndComments() throws {
        // 真实的 ~/.config/ada-vinci/relay-credentials.txt 使用 `key = value`
        // 并以 `#` 注释行开头；导入器必须兼容这种写法，否则整份文件会被忽略。
        let fixture = """
        # ada-relay @ relay.zaowu.team (47.111.119.210)
        client_token = dummy-token==
        admin_token = dummy-admin-token
        win-pc = dummy-machine-token
        """
        try withTempFile(contents: fixture) { url in
            let imported = try ConfigImporter.fromCredentials(url: url)
            // 只按第一个等号切分，值末尾的 `==` 属于 token 本身。
            XCTAssertEqual(imported.clientToken, "dummy-token==",
                           "等号分隔的真实凭据文件必须能导入 client_token")
            XCTAssertNil(imported.relayURL)
            XCTAssertEqual(imported.machines, [])
        }
    }

    func testImportCredentialsNonUTF8ThrowsInvalid() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("credentials.txt")
        try Data([0xFF, 0xFE, 0x00]).write(to: url)
        XCTAssertThrowsError(try ConfigImporter.fromCredentials(url: url)) { error in
            guard let reason = self.assertInvalid(error, url: url) else { return }
            XCTAssertTrue(reason.contains("UTF-8"), "原因应说明编码无效：\(reason)")
        }
    }

    // MARK: - 文件缺失

    func testImportMissingFileThrowsActionableError() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let missingAdaLocal = dir.appendingPathComponent("config.json")
        let missingCredentials = dir.appendingPathComponent("relay-credentials.txt")

        let cases: [(URL, (URL) throws -> ImportedConfig)] = [
            (missingAdaLocal, { try ConfigImporter.fromAdaLocal(url: $0) }),
            (missingCredentials, { try ConfigImporter.fromCredentials(url: $0) }),
        ]
        for (importURL, invoke) in cases {
            XCTAssertThrowsError(try invoke(importURL)) { error in
                guard let importerError = error as? ConfigImporterError,
                      case .missing(let errorURL) = importerError else {
                    return XCTFail("期望 ConfigImporterError.missing，实际：\(error)")
                }
                XCTAssertEqual(errorURL, importURL)
                // 中文、可操作：说明「不存在」并给出具体路径；
                // errorDescription 与 message 保持一致，便于界面直接展示。
                XCTAssertTrue(importerError.message.contains("不存在"),
                              "错误消息应说明文件不存在：\(importerError.message)")
                XCTAssertTrue(importerError.message.contains(importURL.path),
                              "错误消息应包含路径：\(importerError.message)")
                XCTAssertEqual(importerError.errorDescription, importerError.message)
            }
        }
    }

    // MARK: - 默认路径

    func testDefaultURLsPointAtDocumentedLocations() {
        // 默认路径由固定相对路径经 ~ 展开得到，必须落在当前用户主目录下。
        XCTAssertTrue(ConfigImporter.defaultAdaLocalURL.path
            .hasSuffix("Library/Application Support/AdaLocal/config.json"))
        XCTAssertTrue(ConfigImporter.defaultCredentialsURL.path
            .hasSuffix(".config/ada-vinci/relay-credentials.txt"))
        XCTAssertFalse(ConfigImporter.defaultAdaLocalURL.path.contains("~"),
                       "默认路径必须完成 ~ 展开")
        XCTAssertTrue(ConfigImporter.defaultAdaLocalURL.path.hasPrefix(
            FileManager.default.homeDirectoryForCurrentUser.path))
    }
}
