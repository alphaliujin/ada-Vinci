import Foundation
import AdaProtocol

/// 控制端导入的一台/一组被控机 token；原始 token 只存 Keychain。
public struct ImportedMachineToken: Codable, Equatable, Sendable {
    public let id: UUID
    public var label: String
    public var token: String

    public init(id: UUID, label: String, token: String) {
        self.id = id
        self.label = label
        self.token = token
    }
}

public enum MachineTokenStoreError: Error, Equatable, LocalizedError {
    case invalidToken
    case duplicate
    case limit
    case corrupt

    public var errorDescription: String? {
        switch self {
        case .invalidToken:
            return "被控端 token 格式无效：需以 A- 开头且长度足够"
        case .duplicate:
            return "该被控端 token 已导入"
        case .limit:
            return "最多导入 \(MachineTokenScope.maxTokens) 个被控端 token，请先移除不需要的项"
        case .corrupt:
            return "被控端 token 列表已损坏，请重新导入"
        }
    }
}

/// 导入列表的 Keychain JSON 编解码、校验与哈希派生。
public enum MachineTokenStore {
    public static let maxTokens = MachineTokenScope.maxTokens

    public static func load(from store: any SecretStoring) throws -> [ImportedMachineToken] {
        let items = try decode(from: store)
        guard items.count <= maxTokens else { throw MachineTokenStoreError.limit }
        return items
    }

    /// 读取超过上限的列表用于逐项移除；条目本身仍须合法且不重复。
    /// 只供恢复路径使用，绝不用于派生哈希或启动监控。
    public static func loadForRepair(from store: any SecretStoring) throws -> [ImportedMachineToken] {
        try decode(from: store)
    }

    private static func decode(from store: any SecretStoring) throws -> [ImportedMachineToken] {
        guard let raw = try store.get(account: SecretAccounts.machineTokens) else { return [] }
        guard let data = raw.data(using: .utf8),
              let items = try? JSONDecoder().decode([ImportedMachineToken].self, from: data) else {
            throw MachineTokenStoreError.corrupt
        }
        for item in items where !MachineTokenScope.isValidToken(item.token) {
            throw MachineTokenStoreError.corrupt
        }
        guard MachineTokenScope.hashes(items.map(\.token)).count == items.count else {
            throw MachineTokenStoreError.corrupt
        }
        return items
    }

    public static func save(_ items: [ImportedMachineToken], to store: any SecretStoring) throws {
        let data = try JSONEncoder().encode(items)
        guard let raw = String(data: data, encoding: .utf8) else {
            throw MachineTokenStoreError.corrupt
        }
        try store.set(raw, account: SecretAccounts.machineTokens)
    }

    public static func importToken(_ raw: String, label: String,
                                   into items: [ImportedMachineToken]) throws -> [ImportedMachineToken] {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MachineTokenScope.isValidToken(token) else {
            throw MachineTokenStoreError.invalidToken
        }
        let digest = MachineTokenScope.hash(token)
        guard !items.contains(where: { MachineTokenScope.hash($0.token) == digest }) else {
            throw MachineTokenStoreError.duplicate
        }
        guard items.count < maxTokens else {
            throw MachineTokenStoreError.limit
        }
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let item = ImportedMachineToken(
            id: UUID(),
            label: trimmedLabel.isEmpty ? "被控端 token" : trimmedLabel,
            token: token)
        return items + [item]
    }

    public static func remove(id: UUID, from items: [ImportedMachineToken]) -> [ImportedMachineToken] {
        items.filter { $0.id != id }
    }

    public static func hashes(_ items: [ImportedMachineToken]) -> [String] {
        MachineTokenScope.hashes(items.map(\.token))
    }
}
