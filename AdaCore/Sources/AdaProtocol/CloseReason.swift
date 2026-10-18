import Foundation

public enum CloseReason: UInt16, Sendable {
    case normal = 0x0000
    case unknownMachine = 0x0001
    case unauthorized = 0x0002
    case rejected = 0x0003
    case overloaded = 0x0004
    case protocolViolation = 0x0005
    case outputLimit = 0x0006
}

public struct CloseError: Error, Equatable, Sendable {
    public let reason: CloseReason
    public init(_ reason: CloseReason) { self.reason = reason }
}

public func closeReasonData(_ reason: CloseReason) -> Data {
    Data([UInt8(reason.rawValue >> 8), UInt8(reason.rawValue & 0xff)])
}

public func closeReason(from payload: Data) -> CloseReason {
    guard payload.count == 2 else { return .protocolViolation }
    let raw = UInt16(payload[payload.startIndex]) << 8 | UInt16(payload[payload.startIndex + 1])
    return CloseReason(rawValue: raw) ?? .protocolViolation
}
