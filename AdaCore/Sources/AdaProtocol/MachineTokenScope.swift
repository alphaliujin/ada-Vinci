import Foundation
import CryptoKit

/// 被控端 token 的范围工具：控制端导入原始 `A-` token 后，只把 SHA-256
/// 哈希发送给 relay；relay 用同一算法与机器注册时的 `tokenHash` 匹配。
public enum MachineTokenScope {
    public static let maxTokens = 256
    public static let headerName = "X-Ada-Machine-Token-Hashes"

    /// 与 relay 静态 token 校验一致：trim 后 `A-` 前缀且长度 ≥ 16。
    public static func isValidToken(_ raw: String) -> Bool {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.hasPrefix("A-") && token.utf8.count >= 16
    }

    /// trim 后做 SHA-256，输出 64 位小写 hex。
    public static func hash(_ token: String) -> String {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data(trimmed.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// trim、跳过空项、按哈希去重，保持首次出现顺序。
    public static func hashes(_ tokens: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in tokens {
            let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { continue }
            let digest = hash(token)
            if seen.insert(digest).inserted {
                out.append(digest)
            }
        }
        return out
    }
}
