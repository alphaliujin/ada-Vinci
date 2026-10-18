import Foundation

public struct OpenPayload: Sendable {
    public enum ChannelType: String, Sendable {
        case exec
        case tcpForward = "tcp-forward"
    }

    public var type: ChannelType
    public var target: String?
    public var dialAddr: String?

    public init(type: ChannelType, target: String? = nil, dialAddr: String? = nil) {
        self.type = type
        self.target = target
        self.dialAddr = dialAddr
    }

    public init(json: Data) throws {
        guard let obj = try JSONSerialization.jsonObject(with: json) as? [String: Any],
              let rawType = obj["type"] as? String,
              let type = ChannelType(rawValue: rawType) else {
            throw ProtocolError.violation("未知通道类型")
        }
        self.type = type
        self.target = obj["target"] as? String
        self.dialAddr = obj["dialAddr"] as? String
    }

    public func json() throws -> Data {
        var obj: [String: Any] = ["type": type.rawValue]
        if let target { obj["target"] = target }
        if let dialAddr { obj["dialAddr"] = dialAddr }
        return try JSONSerialization.data(withJSONObject: obj)
    }
}
