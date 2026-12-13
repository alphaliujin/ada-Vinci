import Foundation

/// 解析 `host:port`，支持 `127.0.0.1:80`、`example.com:80` 与 `[::1]:80`。
/// 跨平台解析必须一致：Go 的 `net.Dial` 支持 IPv6，Swift 侧不能只按第一个
/// 冒号切分，否则 `[::1]:80` 会被拆成 `[` 与 `:1]:80`。
public enum HostPort {
    public static func parse(_ raw: String) -> (host: String, port: UInt16)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let colon = trimmed.lastIndex(of: ":") else { return nil }
        var host = String(trimmed[..<colon])
        let portText = String(trimmed[trimmed.index(after: colon)...])
        guard let port = UInt16(portText), port > 0 else { return nil }
        if host.hasPrefix("["), host.hasSuffix("]") {
            host.removeFirst()
            host.removeLast()
        }
        guard !host.isEmpty else { return nil }
        return (host, port)
    }
}
