import XCTest
@testable import AdaAgentUI

final class ConfigTests: XCTestCase {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ada-config-\(UUID().uuidString).json")
    }

    func testLoadValidConfig() throws {
        let url = tempURL()
        try Data(#"{"relayURL":"https://relay.example.com","token":"tok-123456","name":"mac-mini"}"#.utf8)
            .write(to: url)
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
        try Data(#"{"relayURL":"ftp://x","token":"tok-123456","name":"m"}"#.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try ConfigLoader.load(from: url)) { error in
            XCTAssertTrue((error as? ConfigError)?.message.contains("relayURL") == true)
        }
    }

    func testEmptyTokenRejectedWithoutEchoingIt() throws {
        let url = tempURL()
        try Data(#"{"relayURL":"https://x.test","token":"","name":"m"}"#.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try ConfigLoader.load(from: url)) { error in
            guard let e = error as? ConfigError else { return XCTFail("类型") }
            XCTAssertTrue(e.message.contains("token"))
            XCTAssertFalse(e.message.contains("tok-123456"))
        }
    }
}
