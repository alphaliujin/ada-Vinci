import Foundation
import AdaProtocol

public let maxLineBytes = 64 << 20

public enum NDJSONError: Error, Equatable {
    case lineTooLong
}

public actor NDJSONWriter {
    private let channel: Channel
    public init(channel: Channel) { self.channel = channel }

    public func sendObject(_ object: [String: Any]) async {
        guard JSONSerialization.isValidJSONObject(object),
              var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        if data.count + 1 > maxLineBytes {
            let fallback: [String: Any] = [
                "jsonrpc": "2.0",
                "id": object["id"] ?? NSNull(),
                "error": ["code": -32603, "message": "响应超过单行上限，请缩小查询范围"],
            ]
            guard var fb = try? JSONSerialization.data(withJSONObject: fallback) else { return }
            fb.append(0x0a)
            try? await channel.write(fb)
            return
        }
        data.append(0x0a)
        try? await channel.write(data)
    }

    public func notification(method: String, data: Data) async {
        await sendObject([
            "jsonrpc": "2.0",
            "method": method,
            "params": ["data": data.base64EncodedString()],
        ])
    }
}

public struct NDJSONReader {
    private let channel: Channel
    private let limit: Int
    private var buffer = Data()
    public init(channel: Channel, limit: Int = maxLineBytes) {
        self.channel = channel
        self.limit = limit
    }

    public mutating func readLine() async throws -> Data? {
        while true {
            if let index = buffer.firstIndex(of: 0x0a) {
                let line = Data(buffer[..<index])
                buffer.removeSubrange(...index)
                if line.isEmpty { continue }
                if line.count > limit { throw NDJSONError.lineTooLong }
                return line
            }
            if buffer.count > limit { throw NDJSONError.lineTooLong }
            guard let chunk = try await channel.read() else {
                if buffer.count > limit { throw NDJSONError.lineTooLong }
                return buffer.isEmpty ? nil : buffer
            }
            buffer.append(chunk)
        }
    }
}
