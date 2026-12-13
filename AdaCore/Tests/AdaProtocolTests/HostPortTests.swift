import XCTest
@testable import AdaProtocol

final class HostPortTests: XCTestCase {
    func testIPv4AndHostname() {
        XCTAssertEqual(HostPort.parse("127.0.0.1:8080")?.host, "127.0.0.1")
        XCTAssertEqual(HostPort.parse("127.0.0.1:8080")?.port, 8080)
        XCTAssertEqual(HostPort.parse("example.com:443")?.host, "example.com")
        XCTAssertEqual(HostPort.parse("example.com:443")?.port, 443)
    }

    func testIPv6BracketedAndBare() {
        XCTAssertEqual(HostPort.parse("[::1]:80")?.host, "::1")
        XCTAssertEqual(HostPort.parse("[::1]:80")?.port, 80)
        XCTAssertEqual(HostPort.parse("[2001:db8::1]:2222")?.host, "2001:db8::1")
        XCTAssertEqual(HostPort.parse("[2001:db8::1]:2222")?.port, 2222)
        // 无括号的 IPv6 也能解析：最后一个冒号后是端口。
        XCTAssertEqual(HostPort.parse("::1:80")?.host, "::1")
        XCTAssertEqual(HostPort.parse("::1:80")?.port, 80)
    }

    func testInvalid() {
        XCTAssertNil(HostPort.parse(""))
        XCTAssertNil(HostPort.parse("127.0.0.1"))
        XCTAssertNil(HostPort.parse("127.0.0.1:"))
        XCTAssertNil(HostPort.parse(":80"))
        XCTAssertNil(HostPort.parse("host:0"))
        XCTAssertNil(HostPort.parse("host:70000"))
        XCTAssertNil(HostPort.parse("[]:80"))
    }
}
