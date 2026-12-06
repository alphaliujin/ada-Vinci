import Foundation
import Darwin

public struct AgentInterface: Equatable, Sendable {
    public let name: String
    public let address: String
    public let isUp: Bool
    public let isLoopback: Bool

    public init(name: String, address: String, isUp: Bool, isLoopback: Bool) {
        self.name = name
        self.address = address
        self.isUp = isUp
        self.isLoopback = isLoopback
    }
}

/// macOS agent 上报私网 IPv4 用：跳过 loopback、down、link-local；优先 en0。
public enum AgentLocalNetwork {
    public static func primaryPrivateIPv4() -> String? {
        primaryPrivateIPv4(from: systemIPv4Interfaces())
    }

    public static func primaryPrivateIPv4(from interfaces: [AgentInterface]) -> String? {
        interfaces
            .filter { $0.isUp && !$0.isLoopback && !$0.address.hasPrefix("169.254.") }
            .sorted { a, b in
                if (a.name == "en0") != (b.name == "en0") { return a.name == "en0" }
                return a.name < b.name
            }
            .first?.address
    }

    private static func systemIPv4Interfaces() -> [AgentInterface] {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return [] }
        defer { freeifaddrs(first) }
        var result: [AgentInterface] = []
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len),
                              &host, socklen_t(host.count), nil, 0,
                              NI_NUMERICHOST) == 0 else { continue }
            let flags = Int32(ifa.ifa_flags)
            result.append(AgentInterface(
                name: String(cString: ifa.ifa_name),
                address: String(cString: host),
                isUp: flags & IFF_UP != 0,
                isLoopback: flags & IFF_LOOPBACK != 0))
        }
        return result
    }
}
