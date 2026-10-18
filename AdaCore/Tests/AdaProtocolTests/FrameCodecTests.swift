import XCTest
@testable import AdaProtocol

final class FrameCodecTests: XCTestCase {
    func testRoundtripAllKinds() throws {
        for kind in FrameKind.allCases {
            let f = Frame(kind: kind, channel: 7, payload: Data([0x01, 0x02, 0x03]))
            XCTAssertEqual(try Frame.decode(f.encode()), f)
        }
    }

    func testEncodeGoldenVector() {
        let f = Frame(kind: .data, channel: 1, payload: Data("hi".utf8))
        XCTAssertEqual(f.encode(), Data([0x02, 0x00, 0x00, 0x00, 0x00, 0x01, 0x68, 0x69]))
    }

    func testDecodeBigEndianChannel() throws {
        let raw = Data([0x02, 0x00, 0x7f, 0x00, 0x00, 0x01])
        XCTAssertEqual(try Frame.decode(raw).channel, 0x7f000001)
    }

    func testDecodeRejectsShortFrame() {
        XCTAssertThrowsError(try Frame.decode(Data([0x01, 0x00, 0x00]))) {
            XCTAssertEqual($0 as? ProtocolError, .shortFrame)
        }
    }

    func testDecodeRejectsUnknownKind() {
        XCTAssertThrowsError(try Frame.decode(Data([0x00, 0, 0, 0, 0, 0]))) {
            XCTAssertEqual($0 as? ProtocolError, .unknownKind(0))
        }
        XCTAssertThrowsError(try Frame.decode(Data([0x08, 0, 0, 0, 0, 0]))) {
            XCTAssertEqual($0 as? ProtocolError, .unknownKind(8))
        }
    }

    func testPayloadBoundary() throws {
        let ok = Frame(kind: .data, channel: 1, payload: Data(repeating: 0x41, count: maxPayload))
        XCTAssertEqual(try Frame.decode(ok.encode()).payload.count, maxPayload)
        let tooBig = Frame(kind: .data, channel: 1, payload: Data(repeating: 0x41, count: maxPayload + 1))
        XCTAssertThrowsError(try Frame.decode(tooBig.encode())) {
            XCTAssertEqual($0 as? ProtocolError, .tooLarge)
        }
    }

    func testFlagsZeroOnEncodeAndPreservedOnDecode() throws {
        let raw = Data([0x02, 0xff, 0, 0, 0, 1])
        XCTAssertEqual(try Frame.decode(raw).flags, 0xff) // 接收方忽略语义
        let encoded = Frame(kind: .data, channel: 1).encode()
        XCTAssertEqual(encoded[1], 0) // 发送方必须置 0
    }
}
