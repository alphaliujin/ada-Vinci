import XCTest
@testable import AdaAgentUI

final class ConfigTests: XCTestCase {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ada-config-\(UUID().uuidString).json")
    }

    private func writeConfig(_ json: String, to url: URL, permissions: Int = 0o600) throws {
        try Data(json.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
    }

    func testLoadValidConfig() throws {
        let url = tempURL()
        try writeConfig(#"{"relayURL":"https://relay.example.com","token":"tok-123456","name":"mac-mini"}"#, to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let cfg = try ConfigLoader.load(from: url)
        XCTAssertEqual(cfg.name, "mac-mini")
        XCTAssertEqual(cfg.relayURL, "https://relay.example.com")
    }

    func testMissingConfigReportsPath() {
        let url = tempURL()
        do {
            _ = try ConfigLoader.load(from: url)
            XCTFail("应抛 missing")
        } catch let e as ConfigError {
            XCTAssertTrue(e.message.contains(url.path))
            XCTAssertTrue(e.message.contains("不存在"))
        } catch {
            XCTFail("错误类型: \(error)")
        }
    }

    func testInvalidRelayURL() throws {
        let url = tempURL()
        try writeConfig(#"{"relayURL":"ftp://x","token":"tok-123456","name":"m"}"#, to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try ConfigLoader.load(from: url)) { error in
            XCTAssertTrue((error as? ConfigError)?.message.contains("relayURL") == true)
        }
    }

    func testEmptyTokenRejectedWithoutEchoingIt() throws {
        let url = tempURL()
        try writeConfig(#"{"relayURL":"https://x.test","token":"","name":"m"}"#, to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try ConfigLoader.load(from: url)) { error in
            guard let e = error as? ConfigError else { return XCTFail("类型") }
            XCTAssertTrue(e.message.contains("token"))
            XCTAssertFalse(e.message.contains("tok-123456"))
        }
    }

    func testGroupOrOtherReadableConfigRejected() throws {
        let url = tempURL()
        try writeConfig(#"{"relayURL":"https://relay.example.com","token":"tok-123456","name":"mac-mini"}"#,
                        to: url, permissions: 0o644)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try ConfigLoader.load(from: url)) { error in
            guard let e = error as? ConfigError else { return XCTFail("应抛 ConfigError，实际: \(error)") }
            XCTAssertTrue(e.message.contains("权限"))
            XCTAssertFalse(e.message.contains("tok-123456"))
        }
    }

    func testOwnerOnlyConfigLoads() throws {
        let url = tempURL()
        try writeConfig(#"{"relayURL":"https://relay.example.com","token":"tok-123456","name":"mac-mini"}"#,
                        to: url, permissions: 0o600)
        defer { try? FileManager.default.removeItem(at: url) }
        let cfg = try ConfigLoader.load(from: url)
        XCTAssertEqual(cfg.token, "tok-123456")
    }
}
