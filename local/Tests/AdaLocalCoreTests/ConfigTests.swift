import XCTest
@testable import AdaLocalCore

final class ConfigTests: XCTestCase {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ada-local-\(UUID().uuidString).json")
    }

    private func write(_ json: String, to url: URL, mode: Int = 0o600) throws {
        try Data(json.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    func testLoadValidConfigWithForwards() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try write(#"""
        {"relayURL":"https://relay.example.com","clientToken":"tok-123456","machines":["win-pc","linux-server"],"forwards":[{"listenPort":3000,"machine":"win-pc","dialAddr":"127.0.0.1:3000"}]}
        """#, to: url)
        let cfg = try LocalConfigStore.load(from: url)
        XCTAssertEqual(cfg.machines, ["win-pc", "linux-server"])
        XCTAssertEqual(cfg.forwards.first?.listenPort, 3000)
    }

    func testMissingConfigReportsPath() {
        let url = tempURL()
        do {
            _ = try LocalConfigStore.load(from: url)
            XCTFail("应 missing")
        } catch let e as LocalConfigError {
            XCTAssertTrue(e.message.contains(url.path))
            XCTAssertTrue(e.message.contains("不存在"))
        } catch { XCTFail("\(error)") }
    }

    func testTooPermissiveConfigRejected() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try write(#"{"relayURL":"https://x.test","clientToken":"tok-123456","machines":["m"],"forwards":[]}"#, to: url, mode: 0o644)
        XCTAssertThrowsError(try LocalConfigStore.load(from: url)) { error in
            XCTAssertTrue((error as? LocalConfigError)?.message.contains("chmod 600") == true)
        }
    }

    func testIPv6DialAddrAccepted() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try write(#"{"relayURL":"https://x.test","clientToken":"tok-123456","machines":["m"],"forwards":[{"listenPort":3000,"machine":"m","dialAddr":"[::1]:3000"}]}"#, to: url)
        let cfg = try LocalConfigStore.load(from: url)
        XCTAssertEqual(cfg.forwards.first?.dialAddr, "[::1]:3000")
    }

    func testInvalidForwardsRejected() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try write(#"{"relayURL":"https://x.test","clientToken":"tok-123456","machines":["m"],"forwards":[{"listenPort":3000,"machine":"m","dialAddr":"bad"}]}"#, to: url)
        XCTAssertThrowsError(try LocalConfigStore.load(from: url))
    }

    func testNonLoopbackPlaintextRelayRejected() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try write(#"{"relayURL":"ws://relay.example.com","clientToken":"tok-123456","machines":["m"],"forwards":[]}"#, to: url)
        XCTAssertThrowsError(try LocalConfigStore.load(from: url)) { error in
            XCTAssertTrue((error as? LocalConfigError)?.message.contains("ADA_ALLOW_INSECURE") == true)
        }
    }

    func testLoopbackPlaintextRelayAccepted() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try write(#"{"relayURL":"ws://127.0.0.1:8080","clientToken":"tok-123456","machines":["m"],"forwards":[]}"#, to: url)
        XCTAssertNoThrow(try LocalConfigStore.load(from: url))
    }

    func testSaveRoundtripAndPermissions() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let cfg = LocalFileConfig(relayURL: "https://x.test", clientToken: "tok-123456",
                                  machines: ["m"], forwards: [])
        try LocalConfigStore.save(cfg, to: url)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try LocalConfigStore.load(from: url), cfg)
    }

    func testForwardSpecParsing() throws {
        let cfg = try ForwardSpec.parse(localPort: "3000", target: "win-pc:5432")
        XCTAssertEqual(cfg.listenPort, 3000)
        XCTAssertEqual(cfg.machine, "win-pc")
        XCTAssertEqual(cfg.dialAddr, "127.0.0.1:5432")
        XCTAssertThrowsError(try ForwardSpec.parse(localPort: "0", target: "m:1"))
        XCTAssertThrowsError(try ForwardSpec.parse(localPort: "3000", target: "bad"))
    }
}
