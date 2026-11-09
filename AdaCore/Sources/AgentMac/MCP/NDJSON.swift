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
    /// 未扫描区起点：append 后只从这里向后找换行。长行按分块到达时每次只
    /// 扫描新增部分，避免整段缓冲重复扫描（O(n²) → O(n)）。
    /// Data 索引在 removeSubrange 后失效，消费一行后必须重置为 buffer.startIndex。
    private var unscannedStart: Data.Index = Data().startIndex
    public init(channel: Channel, limit: Int = maxLineBytes) {
        self.channel = channel
        self.limit = limit
    }

    public mutating func readLine() async throws -> Data? {
        while true {
            // 切片视图 O(1) 共享存储，firstIndex 返回的索引在 buffer 中依然有效。
            if let index = buffer[unscannedStart..<buffer.endIndex].firstIndex(of: 0x0a) {
                let line = Data(buffer[..<index])
                buffer.removeSubrange(...index)
                unscannedStart = buffer.startIndex // 移除使旧索引失效
                if line.isEmpty { continue }
                if line.count > limit {
                    unscannedStart = buffer.startIndex
                    throw NDJSONError.lineTooLong
                }
                return line
            }
            if buffer.count > limit {
                unscannedStart = buffer.startIndex
                throw NDJSONError.lineTooLong
            }
            guard let chunk = try await channel.read() else {
                if buffer.count > limit {
                    unscannedStart = buffer.startIndex
                    throw NDJSONError.lineTooLong
                }
                return buffer.isEmpty ? nil : buffer
            }
            buffer.append(chunk)
        }
    }
}
