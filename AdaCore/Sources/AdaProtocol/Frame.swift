import Foundation

public let frameHeaderSize = 6
public let maxPayload = 32_768
public let initialWindow = 262_144

public enum FrameKind: UInt8, CaseIterable, Sendable {
    case open = 0x01
    case data = 0x02
    case close = 0x03
    case ping = 0x04
    case pong = 0x05
    case window = 0x06
    case event = 0x07
}

public enum ProtocolError: Error, Equatable, Sendable {
    case shortFrame
    case tooLarge
    case unknownKind(UInt8)
    case violation(String)
}

public struct Frame: Equatable, Sendable {
    public var kind: FrameKind
    public var flags: UInt8
    public var channel: UInt32
    public var payload: Data

    // flags 参数仅为解码对称保留；发送方一律置 0（protocol.md §3）。
    public init(kind: FrameKind, flags: UInt8 = 0, channel: UInt32 = 0, payload: Data = Data()) {
        self.kind = kind
        self.flags = flags & 0
        self.channel = channel
        self.payload = payload
    }

    public func encode() -> Data {
        var out = Data(capacity: frameHeaderSize + payload.count)
        out.append(kind.rawValue)
        out.append(0)
        out.append(UInt8((channel >> 24) & 0xff))
        out.append(UInt8((channel >> 16) & 0xff))
        out.append(UInt8((channel >> 8) & 0xff))
        out.append(UInt8(channel & 0xff))
        out.append(payload)
        return out
    }

    public static func decode(_ data: Data) throws -> Frame {
        guard data.count >= frameHeaderSize else { throw ProtocolError.shortFrame }
        let kindByte = data[data.startIndex]
        guard let kind = FrameKind(rawValue: kindByte) else {
            throw ProtocolError.unknownKind(kindByte)
        }
        guard data.count - frameHeaderSize <= maxPayload else { throw ProtocolError.tooLarge }
        let channel = UInt32(data[data.startIndex + 2]) << 24
            | UInt32(data[data.startIndex + 3]) << 16
            | UInt32(data[data.startIndex + 4]) << 8
            | UInt32(data[data.startIndex + 5])
        var frame = Frame(kind: kind, channel: channel,
                          payload: Data(data.dropFirst(frameHeaderSize)))
        // 接收方必须忽略 flags 语义，但保留其原始值（protocol.md §3）。
        frame.flags = data[data.startIndex + 1]
        return frame
    }
}
