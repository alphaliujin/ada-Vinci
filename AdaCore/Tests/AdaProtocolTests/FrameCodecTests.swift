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

    // MARK: - 定种伪随机（无外部依赖）

    /// 定种 SplitMix64：同一种子跨平台可复现，不依赖 SystemRandomNumberGenerator。
    private struct SplitMix64: RandomNumberGenerator {
        private var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// 2000 帧定种随机往返：任意 kind/channel/payload 长度（0...32768）编码后必须无损解码。
    func testSeededRandomRoundtrip2000Frames() throws {
        var rng = SplitMix64(seed: 0x5EED_0001_2026_1018)
        for _ in 0..<2000 {
            let kind = FrameKind.allCases[Int(rng.next() % UInt64(FrameKind.allCases.count))]
            let channel = UInt32(truncatingIfNeeded: rng.next())
            let length = Int(rng.next() % UInt64(maxPayload + 1))
            let payload = Data((0..<length).map { _ in UInt8(rng.next() & 0xff) })
            let frame = Frame(kind: kind, channel: channel, payload: payload)
            XCTAssertEqual(try Frame.decode(frame.encode()), frame)
        }
    }

    /// 定种随机截断：头不足 6 字节必抛 shortFrame；头部完整时截断只是更短的合法帧
    ///（协议无 payload 长度字段），其 payload 恰为截断后的字节。
    func testSeededRandomTruncation() throws {
        var rng = SplitMix64(seed: 0xC0FF_EE00_2026_1018)
        for _ in 0..<500 {
            let kind = FrameKind.allCases[Int(rng.next() % UInt64(FrameKind.allCases.count))]
            let length = Int(rng.next() % 256)
            let full = Frame(
                kind: kind, channel: UInt32(truncatingIfNeeded: rng.next()),
                payload: Data((0..<length).map { _ in UInt8(rng.next() & 0xff) })
            ).encode()
            for cut in 0..<min(frameHeaderSize, full.count) {
                XCTAssertThrowsError(try Frame.decode(Data(full.prefix(cut)))) {
                    XCTAssertEqual($0 as? ProtocolError, .shortFrame)
                }
            }
            if full.count > frameHeaderSize {
                let cut = frameHeaderSize + Int(rng.next() % UInt64(full.count - frameHeaderSize))
                let truncated = try Frame.decode(Data(full.prefix(cut)))
                XCTAssertEqual(truncated.payload.count, cut - frameHeaderSize)
                XCTAssertEqual(truncated.kind, kind)
            }
        }
    }

    /// 定种随机超大 payload（32769...32769+4096）必抛 tooLarge。
    func testSeededRandomOversizePayloadsThrow() throws {
        var rng = SplitMix64(seed: 0x0BAD_F00D_2026_1018)
        for _ in 0..<100 {
            let over = maxPayload + 1 + Int(rng.next() % 4096)
            let raw = Frame(kind: .data, channel: 1, payload: Data(repeating: 0x42, count: over)).encode()
            XCTAssertThrowsError(try Frame.decode(raw)) {
                XCTAssertEqual($0 as? ProtocolError, .tooLarge)
            }
        }
    }
}
