// LocalNetwork.swift
// 自 AdaLocal（local/Sources/AdaLocalCore/LocalNetwork.swift）原样复制，
// 仅调整文件头注释与模块归属；本机私网 IPv4 接口选取逻辑保持不变，
// 由 RelayConnection 在注册时上报私网地址。

import Foundation
import Darwin

public struct LocalInterface: Equatable, Sendable {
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

public enum LocalNetwork {
    /// 首选本机私网 IPv4：跳过 loopback、down、link-local；优先 en0，其余按接口名字典序。
    public static func primaryPrivateIPv4() -> String? {
        primaryPrivateIPv4(from: systemIPv4Interfaces())
    }

    /// 纯函数（测试注入用）。
    public static func primaryPrivateIPv4(from interfaces: [LocalInterface]) -> String? {
        interfaces
            .filter { $0.isUp && !$0.isLoopback && !$0.address.hasPrefix("169.254.") }
            .sorted { a, b in
                if (a.name == "en0") != (b.name == "en0") { return a.name == "en0" }
                return a.name < b.name
            }
            .first?.address
    }

    private static func systemIPv4Interfaces() -> [LocalInterface] {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return [] }
        defer { freeifaddrs(first) }
        var result: [LocalInterface] = []
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len),
                              &host, socklen_t(host.count), nil, 0,
                              NI_NUMERICHOST) == 0 else { continue }
            let flags = Int32(ifa.ifa_flags)
            result.append(LocalInterface(
                name: String(cString: ifa.ifa_name),
                address: String(cString: host),
                isUp: flags & IFF_UP != 0,
                isLoopback: flags & IFF_LOOPBACK != 0))
        }
        return result
    }
}
