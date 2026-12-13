import XCTest
@testable import AgentMacUI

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

    func testNonLoopbackPlaintextRelayRejected() throws {
        let url = tempURL()
        try writeConfig(#"{"relayURL":"ws://relay.example.com","token":"tok-123456","name":"m"}"#, to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try ConfigLoader.load(from: url)) { error in
            XCTAssertTrue((error as? ConfigError)?.message.contains("ADA_ALLOW_INSECURE") == true)
        }
    }

    func testLoopbackPlaintextRelayAccepted() throws {
        let url = tempURL()
        try writeConfig(#"{"relayURL":"ws://127.0.0.1:8080","token":"tok-123456","name":"m"}"#, to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNoThrow(try ConfigLoader.load(from: url))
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

    func testMigratesLegacyConfigWithOwnerOnlyPermissions() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agent-mac-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let legacy = dir.appendingPathComponent("Legacy/config.json")
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try writeConfig(#"{"relayURL":"https://r.test","token":"tok-123456","name":"mac-mini"}"#, to: legacy)
        let fresh = dir.appendingPathComponent("agent-mac/config.json")

        let cfg = try ConfigLoader.load(from: fresh, legacyURL: legacy)

        XCTAssertEqual(cfg.name, "mac-mini")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: fresh.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }
}
