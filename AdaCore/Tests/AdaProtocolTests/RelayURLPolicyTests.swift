import XCTest
@testable import AdaProtocol

final class RelayURLPolicyTests: XCTestCase {
    private func permits(_ raw: String, allowInsecure: Bool = false) -> Bool {
        RelayURLPolicy.permits(URL(string: raw)!, allowInsecure: allowInsecure)
    }

    func testTLSAlwaysAllowed() {
        XCTAssertTrue(permits("https://relay.example.com"))
        XCTAssertTrue(permits("wss://relay.example.com"))
        XCTAssertTrue(permits("https://127.0.0.1:8443"))
    }

    func testLoopbackPlaintextAllowedByDefault() {
        XCTAssertTrue(permits("http://localhost:8080"))
        XCTAssertTrue(permits("ws://127.0.0.1:8080"))
        XCTAssertTrue(permits("http://127.8.9.10:8080"))
        XCTAssertTrue(permits("ws://[::1]:8080"))
    }

    func testNonLoopbackPlaintextRejectedByDefault() {
        XCTAssertFalse(permits("http://relay.example.com"))
        XCTAssertFalse(permits("ws://192.168.1.10:8080"))
        XCTAssertFalse(permits("http://128.0.0.1"))
        XCTAssertFalse(permits("http://0.0.0.0:8080"))
    }

    func testExplicitInsecureOverride() {
        XCTAssertTrue(permits("http://relay.example.com", allowInsecure: true))
        XCTAssertTrue(permits("ws://192.168.1.10:8080", allowInsecure: true))
    }

    func testUnsupportedSchemeRejected() {
        XCTAssertFalse(permits("ftp://relay.example.com"))
        XCTAssertFalse(URL(string: "file:///tmp/x").map { RelayURLPolicy.permits($0) } ?? false)
    }
}
