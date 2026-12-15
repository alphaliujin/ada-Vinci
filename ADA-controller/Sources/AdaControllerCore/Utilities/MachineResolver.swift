// MachineResolver.swift
// 机器标识解析：把工具参数 machine 解析回会话绑定中保存的规范标识。
//
// relay 注册表唯一键是「主机名（私网IP）」复合串（如
// WIN-LA874NJ8C95（10.67.58.241）），它同时用于路由与展示。模型或用户
// 常只传主机名或私网 IP，或写成半角括号/不同大小写；这里把这些写法
// 统一解析回规范标识，匹配失败时保留候选列表供上层报错。
//
// 匹配规则：
// - 先按规范化后的完整标识精确匹配；
// - 再按别名匹配：复合标识中的主机名、括号内的 IP（含 IPv6 去括号形式），
//   以及调用方额外提供的别名（如直连机器的 host）；
// - 规范化 = 去首尾空白 + Unicode 兼容分解（NFKC，全角转半角）+ 大小写折叠；
// - 一个别名命中多台机器时返回 ambiguous，绝不静默选一台。

import Darwin
import Foundation

public struct MachineResolver: Equatable, Sendable {
    public enum Resolution: Equatable, Sendable {
        case matched(String)
        case ambiguous([String])
        case notFound
    }

    /// 允许列表中的规范标识（保持传入顺序、去重去空白），用于报错时回显候选。
    public let candidates: [String]

    private let exactMatches: [String: Set<String>]
    private let aliasMatches: [String: Set<String>]

    public init(candidates rawCandidates: [String],
                additionalAliases: [String: [String]] = [:]) {
        var seen = Set<String>()
        var candidates: [String] = []
        for raw in rawCandidates {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name).inserted else { continue }
            candidates.append(name)
        }
        self.candidates = candidates

        var exactMatches: [String: Set<String>] = [:]
        var aliasMatches: [String: Set<String>] = [:]
        var aliasesByCanonical: [String: [String]] = [:]
        for (canonical, aliases) in additionalAliases {
            let key = canonical.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            aliasesByCanonical[key, default: []].append(contentsOf: aliases)
        }

        for machine in candidates {
            exactMatches[Self.matchKey(machine), default: []].insert(machine)
            var aliases = Self.identityAliases(machine)
            aliases.append(contentsOf: aliasesByCanonical[machine] ?? [])
            for alias in aliases {
                let key = Self.matchKey(alias)
                guard !key.isEmpty else { continue }
                aliasMatches[key, default: []].insert(machine)
            }
        }
        self.exactMatches = exactMatches
        self.aliasMatches = aliasMatches
    }

    public func resolve(_ input: String) -> Resolution {
        let key = Self.matchKey(input)
        guard !key.isEmpty else { return .notFound }
        if let exact = exactMatches[key], !exact.isEmpty {
            return Self.resolution(for: exact)
        }
        if let aliases = aliasMatches[key], !aliases.isEmpty {
            return Self.resolution(for: aliases)
        }
        return .notFound
    }

    // MARK: - 私有实现

    private static func resolution(for matches: Set<String>) -> Resolution {
        if matches.count == 1, let only = matches.first { return .matched(only) }
        return .ambiguous(matches.sorted())
    }

    /// 匹配键：去首尾空白 → NFKC（全角转半角）→ 大小写/宽度不敏感折叠。
    private static func matchKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
    }

    /// 从「主机名（IP）」复合标识中拆出主机名与 IP 别名。
    private static func identityAliases(_ canonical: String) -> [String] {
        var result = [canonical]
        guard let close = canonical.lastIndex(where: { $0 == "）" || $0 == ")" }),
              canonical.index(after: close) == canonical.endIndex else {
            return result
        }
        let openChar: Character = canonical[close] == "）" ? "（" : "("
        guard let open = canonical[..<close].lastIndex(of: openChar) else { return result }
        let host = String(canonical[..<open])
        let ipRaw = String(canonical[canonical.index(after: open)..<close])
        guard let ip = normalizedIP(ipRaw) else { return result }
        if !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            result.append(host)
        }
        result.append(ipRaw)
        result.append(ip)
        return result
    }

    /// 校验括号内文本是合法 IP；IPv6 允许带方括号并返回去括号形式。
    private static func normalizedIP(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("["), text.hasSuffix("]") {
            text = String(text.dropFirst().dropLast())
        }
        var addr4 = in_addr()
        if inet_pton(AF_INET, text, &addr4) == 1 { return text }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, text, &addr6) == 1 { return text }
        return nil
    }
}
