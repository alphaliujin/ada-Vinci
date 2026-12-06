import XCTest
@testable import AgentMac

final class LocalNetworkTests: XCTestCase {
    private func iface(_ name: String, _ address: String,
                       up: Bool = true, loopback: Bool = false) -> AgentInterface {
        AgentInterface(name: name, address: address, isUp: up, isLoopback: loopback)
    }

    func testSkipsLoopbackDownAndLinkLocal() {
        let interfaces = [
            iface("lo0", "127.0.0.1", loopback: true),
            iface("en5", "169.254.10.1"),
            iface("en3", "10.0.0.9", up: false),
            iface("en1", "192.168.1.23"),
        ]
        XCTAssertEqual(AgentLocalNetwork.primaryPrivateIPv4(from: interfaces), "192.168.1.23")
    }

    func testPrefersEn0OverAlphabeticalOrder() {
        let interfaces = [
            iface("awdl0", "10.1.1.1"),
            iface("en0", "192.168.1.23"),
        ]
        XCTAssertEqual(AgentLocalNetwork.primaryPrivateIPv4(from: interfaces), "192.168.1.23")
    }

    func testFallsBackToInterfaceNameOrder() {
        let interfaces = [iface("en2", "10.0.0.2"), iface("en1", "10.0.0.1")]
        XCTAssertEqual(AgentLocalNetwork.primaryPrivateIPv4(from: interfaces), "10.0.0.1")
    }

    func testNoCandidatesReturnsNil() {
        let interfaces = [iface("lo0", "127.0.0.1", loopback: true)]
        XCTAssertNil(AgentLocalNetwork.primaryPrivateIPv4(from: interfaces))
    }
}
