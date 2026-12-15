// MachineResolverTests.swift
// 机器标识解析：relay 身份键是「主机名（私网IP）」复合串，
// 工具参数 machine 允许填完整标识、主机名或私网 IP（大小写/全半角不敏感），
// 一律解析回会话绑定中保存的规范标识后再路由。

import XCTest
@testable import AdaControllerCore

final class MachineResolverTests: XCTestCase {

    private static let winKey = "WIN-LA874NJ8C95（10.67.58.241）"

    private func makeResolver(_ machines: [String],
                              aliases: [String: [String]] = [:]) -> MachineResolver {
        MachineResolver(candidates: machines, additionalAliases: aliases)
    }

    // MARK: - 复合身份键的三种写法

    func testResolvesFullCompositeIdentity() {
        let resolver = makeResolver([Self.winKey])
        XCTAssertEqual(resolver.resolve(Self.winKey), .matched(Self.winKey))
    }

    func testResolvesHostname() {
        let resolver = makeResolver([Self.winKey])
        XCTAssertEqual(resolver.resolve("WIN-LA874NJ8C95"), .matched(Self.winKey))
    }

    func testResolvesPrivateIP() {
        let resolver = makeResolver([Self.winKey])
        XCTAssertEqual(resolver.resolve("10.67.58.241"), .matched(Self.winKey))
    }

    func testMatchingIsCaseInsensitive() {
        let resolver = makeResolver([Self.winKey])
        XCTAssertEqual(resolver.resolve("win-la874nj8c95"), .matched(Self.winKey))
        XCTAssertEqual(resolver.resolve("win-la874nj8c95(10.67.58.241)"), .matched(Self.winKey))
    }

    func testMatchingIsWidthInsensitiveAndTrimsWhitespace() {
        let resolver = makeResolver([Self.winKey])
        XCTAssertEqual(resolver.resolve("  WIN-LA874NJ8C95（10.67.58.241） \n"),
                       .matched(Self.winKey))
        // 全角字母/数字等同半角写法也能命中。
        XCTAssertEqual(resolver.resolve("ＷＩＮ－ＬＡ８７４ＮＪ８Ｃ９５"), .matched(Self.winKey))
    }

    func testIPv6IdentityMatchesBracketedAndPlainForms() {
        let key = "mac（[fd00::5]）"
        let resolver = makeResolver([key])
        XCTAssertEqual(resolver.resolve("mac"), .matched(key))
        XCTAssertEqual(resolver.resolve("[fd00::5]"), .matched(key))
        XCTAssertEqual(resolver.resolve("fd00::5"), .matched(key))
        XCTAssertEqual(resolver.resolve("FD00::5"), .matched(key))
    }

    // MARK: - 简单机器名与直连别名

    func testPlainMachineNameMatchesCaseInsensitively() {
        let resolver = makeResolver(["win-pc", "mac-mini"])
        XCTAssertEqual(resolver.resolve("WIN-PC"), .matched("win-pc"))
        XCTAssertEqual(resolver.resolve(" mac-mini "), .matched("mac-mini"))
    }

    func testAdditionalAliasesResolveToCanonicalName() {
        let resolver = makeResolver(["vps"], aliases: ["vps": ["10.1.1.9", "vps.example.com"]])
        XCTAssertEqual(resolver.resolve("10.1.1.9"), .matched("vps"))
        XCTAssertEqual(resolver.resolve("VPS.EXAMPLE.COM"), .matched("vps"))
    }

    // MARK: - 歧义与未命中

    func testSharedHostnameIsAmbiguous() {
        let a = "alpha（10.0.0.1）"
        let b = "alpha（10.0.0.2）"
        let resolver = makeResolver([b, a])
        XCTAssertEqual(resolver.resolve("alpha"), .ambiguous([a, b]))
        XCTAssertEqual(resolver.resolve("10.0.0.1"), .matched(a))
        XCTAssertEqual(resolver.resolve("10.0.0.2"), .matched(b))
    }

    func testExactCanonicalWinsOverAnotherMachinesHostnameAlias() {
        let plain = "foo"
        let composite = "foo（10.0.0.1）"
        let resolver = makeResolver([plain, composite])
        XCTAssertEqual(resolver.resolve("foo"), .matched(plain))
    }

    func testUnknownMachineIsNotFound() {
        let resolver = makeResolver([Self.winKey])
        XCTAssertEqual(resolver.resolve("other-host"), .notFound)
        XCTAssertEqual(resolver.resolve(""), .notFound)
        XCTAssertEqual(resolver.resolve("   "), .notFound)
    }

    func testNonIPParenthesizedSuffixIsNotTreatedAsAlias() {
        let key = "host（not-an-ip）"
        let resolver = makeResolver([key])
        XCTAssertEqual(resolver.resolve(key), .matched(key))
        XCTAssertEqual(resolver.resolve("not-an-ip"), .notFound)
    }

    func testCandidatesPreserveOrderAndDeduplicate() {
        let resolver = makeResolver(["b", "a", " b "])
        XCTAssertEqual(resolver.candidates, ["b", "a"])
    }
}
