import Foundation

/// relay 地址的明文传输策略：Bearer token 随每个连接发送，
/// 非回环地址上的 http/ws 等同于公开凭据。仅本地开发可显式放行。
public enum RelayURLPolicy {
    public static let allowInsecureEnv = "ADA_ALLOW_INSECURE"

    public static var allowsInsecureTransport: Bool {
        ProcessInfo.processInfo.environment[allowInsecureEnv] == "1"
    }

    /// 地址可否用于建立连接：https/wss 总是允许；http/ws 仅回环主机、
    /// 或显式设置 ADA_ALLOW_INSECURE=1 时允许；其余 scheme 拒绝。
    public static func permits(
        _ url: URL, allowInsecure: Bool = RelayURLPolicy.allowsInsecureTransport
    ) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host else { return false }
        switch scheme {
        case "https", "wss":
            return true
        case "http", "ws":
            return allowInsecure || isLoopback(host: host)
        default:
            return false
        }
    }

    public static func isLoopback(host: String) -> Bool {
        var h = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if h.hasPrefix("["), h.hasSuffix("]") {
            h.removeFirst()
            h.removeLast()
        }
        if h == "localhost" || h == "::1" { return true }
        let parts = h.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "127" else { return false }
        return parts.allSatisfy { UInt8($0) != nil }
    }
}
