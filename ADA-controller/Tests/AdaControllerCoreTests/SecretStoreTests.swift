// SecretStoreTests.swift
// SecretStoring / EnvironmentSecrets / SecretMasker 的契约测试。
//
// 覆盖：
// - InMemorySecretStore 的 set/get/delete 语义：nil 删除、缺失返回 nil、
//   不同账户互不影响、删除不存在的账户保持幂等；
// - EnvironmentSecrets 以「键名排序的 JSON 对象」往返环境变量密钥；
// - 非法 JSON、顶层非对象、值非字符串时被拒绝并给出中文错误；
// - SecretMasker 只掩码 32 位及以上的疑似密钥长串，普通文本、中文、
//   主机名（点号不在匹配字符类中）保持原样；
// - Bearer 授权头（大小写不敏感）整体掩码为「Bearer <已掩码>」。
//
// 约定：单元测试只使用 InMemorySecretStore，绝不触碰真实钥匙串
// （KeychainSecretStore 依赖签名与用户授权，不在测试中执行）。

import Foundation
import XCTest
@testable import AdaControllerCore

final class SecretStoreTests: XCTestCase {

    // MARK: - 内存密钥存储

    func testInMemoryStoreSetGetDelete() throws {
        let store = InMemorySecretStore()

        // 缺失的账户返回 nil，而不是抛错。
        XCTAssertNil(try store.get(account: SecretAccounts.clientToken))

        // 写入后可读回。
        try store.set("token-abc", account: SecretAccounts.clientToken)
        XCTAssertEqual(try store.get(account: SecretAccounts.clientToken), "token-abc")

        // 覆盖写入。
        try store.set("token-def", account: SecretAccounts.clientToken)
        XCTAssertEqual(try store.get(account: SecretAccounts.clientToken), "token-def")

        // 不同账户互不影响。
        let environmentJSON = #"{"ANTHROPIC_AUTH_TOKEN":"x"}"#
        try store.set(environmentJSON, account: SecretAccounts.claudeEnvironment)
        XCTAssertEqual(try store.get(account: SecretAccounts.claudeEnvironment),
                       environmentJSON)
        XCTAssertEqual(try store.get(account: SecretAccounts.clientToken), "token-def")

        // nil 删除：删除后返回 nil。
        try store.set(nil, account: SecretAccounts.clientToken)
        XCTAssertNil(try store.get(account: SecretAccounts.clientToken))

        // 删除不存在的账户不抛错（幂等），便于调用方无脑「先删后写」。
        XCTAssertNoThrow(try store.set(nil, account: "missing-account"))
    }

    func testSecretAccountsConstants() {
        // 账户名是与钥匙串中既有条目（及设计文档）约定的固定值，不得漂移。
        XCTAssertEqual(SecretAccounts.clientToken, "client-token")
        XCTAssertEqual(SecretAccounts.claudeEnvironment, "claude-environment")
    }

    func testDirectSSHPasswordAccountName() throws {
        let id = try XCTUnwrap(UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF"))
        XCTAssertEqual(SecretAccounts.directSSHPassword(id: id),
                       "direct-ssh-password.01234567-89ab-cdef-0123-456789abcdef",
                       "密码账户名必须按小写 UUID 稳定生成")
    }

    // MARK: - 环境变量密钥的 JSON 编解码

    func testEnvironmentSecretsRoundTrip() throws {
        let secrets = [
            "ANTHROPIC_AUTH_TOKEN": "x",
            "ANTHROPIC_BASE_URL": "https://gateway.example",
        ]
        let encoded = try EnvironmentSecrets.encode(secrets)
        XCTAssertEqual(try EnvironmentSecrets.decode(encoded), secrets)

        // 空字典同样应无损往返（清除全部环境变量时的合法状态）。
        XCTAssertEqual(try EnvironmentSecrets.decode(try EnvironmentSecrets.encode([:])), [:])
    }

    func testEnvironmentSecretsEncodeSortsKeys() throws {
        // JSONEncoder.sortedKeys：键按字典序输出，便于比较与人工排查。
        let encoded = try EnvironmentSecrets.encode(["B": "2", "A": "1"])
        XCTAssertEqual(encoded, #"{"A":"1","B":"2"}"#)
    }

    func testEnvironmentSecretsDecodeRejectsMalformedAndNonObject() {
        // 非法 JSON、顶层非对象、值非字符串都必须被拒绝：
        // 钥匙串里存的应当是纯字符串键值对，其余内容一律视为损坏。
        let badInputs = [
            "not json",
            "[1,2,3]",
            #""just a string""#,
            #"{"A":1}"#,
            "",
        ]
        for badJSON in badInputs {
            XCTAssertThrowsError(try EnvironmentSecrets.decode(badJSON),
                                 "非法环境变量密钥 JSON「\(badJSON)」应被拒绝") { error in
                guard let secretError = error as? SecretError,
                      case .invalid(let message) = secretError else {
                    return XCTFail("期望 SecretError.invalid，实际：\(error)")
                }
                XCTAssertTrue(message.contains("环境变量"),
                              "错误信息应为中文并指明环境变量：\(message)")
                XCTAssertTrue(message.contains("JSON"),
                              "错误信息应指明 JSON：\(message)")
            }
        }
    }

    // MARK: - 日志掩码

    func testMaskerMasksLongTokensButLeavesNormalText() {
        // 32 位整为阈值边界：32 位及以上被掩码。
        let token = String(repeating: "a", count: 32)
        let shortToken = String(repeating: "b", count: 31)

        XCTAssertEqual(SecretMasker.mask(token), "<已掩码>")
        // 31 位不满足阈值，保持原样。
        XCTAssertEqual(SecretMasker.mask(shortToken), shortToken)

        // 一行里的多个疑似密钥串全部掩码；空格与逗号不在字符类中，是天然分隔符。
        XCTAssertEqual(SecretMasker.mask("first \(token), second \(token)"),
                       "first <已掩码>, second <已掩码>")

        // 普通文本、中文、主机名（点号不在匹配字符类中）保持原样。
        let normal = "请访问 relay.zaowu.team 查看日志，错误码 E401，耗时 3.5 秒。"
        XCTAssertEqual(SecretMasker.mask(normal), normal)
        XCTAssertEqual(SecretMasker.mask("short-token-123"), "short-token-123")
        // 已掩码文本重复掩码应保持不变（幂等，避免出现套娃标记）。
        XCTAssertEqual(SecretMasker.mask("<已掩码>"), "<已掩码>")
    }

    func testMaskerMasksBearerHeader() {
        // Bearer 头无论令牌长短都整体掩码（短令牌不满足 32 位阈值，
        // 由 Bearer 规则单独覆盖）；Bearer 关键字大小写不敏感。
        XCTAssertEqual(SecretMasker.mask("Authorization: Bearer abc123"),
                       "Authorization: Bearer <已掩码>")
        XCTAssertEqual(SecretMasker.mask("authorization: bearer sk-live-0123456789"),
                       "authorization: Bearer <已掩码>")

        // 超长令牌同时命中最长串规则，也只留下一个掩码标记。
        let longToken = String(repeating: "z", count: 40)
        XCTAssertEqual(SecretMasker.mask("Authorization: Bearer \(longToken)"),
                       "Authorization: Bearer <已掩码>")

        // 已掩码的 Bearer 头重复掩码保持不变。
        XCTAssertEqual(SecretMasker.mask("Authorization: Bearer <已掩码>"),
                       "Authorization: Bearer <已掩码>")
        // 孤立的 bearer 单词（后面没有令牌）不受影响。
        XCTAssertEqual(SecretMasker.mask("bearer"), "bearer")
    }
}
