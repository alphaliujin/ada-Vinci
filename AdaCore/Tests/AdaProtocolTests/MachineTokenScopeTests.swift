import XCTest
@testable import AdaProtocol

final class MachineTokenScopeTests: XCTestCase {
    func testHashKnownVector() {
        XCTAssertEqual(
            MachineTokenScope.hash("abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testHashTrimsWhitespace() {
        XCTAssertEqual(MachineTokenScope.hash("  abc  "), MachineTokenScope.hash("abc"))
    }

    func testValidation() {
        XCTAssertTrue(MachineTokenScope.isValidToken("A-0123456789abcdef"))
        XCTAssertFalse(MachineTokenScope.isValidToken(""))
        XCTAssertFalse(MachineTokenScope.isValidToken("C-0123456789abcdef"))
        XCTAssertFalse(MachineTokenScope.isValidToken("a-0123456789abcdef"))
        XCTAssertFalse(MachineTokenScope.isValidToken("A-short"))
        XCTAssertFalse(MachineTokenScope.isValidToken("   "))
    }

    func testHashesTrimDedupePreservingOrder() {
        let first = "A-0123456789abcdef"
        let second = "A-fedcba9876543210"
        XCTAssertEqual(
            MachineTokenScope.hashes([" \(first) ", first, second, "  "]),
            [MachineTokenScope.hash(first), MachineTokenScope.hash(second)])
    }

    func testConstants() {
        XCTAssertEqual(MachineTokenScope.maxTokens, 256)
        XCTAssertEqual(MachineTokenScope.headerName, "X-Ada-Machine-Token-Hashes")
    }
}
