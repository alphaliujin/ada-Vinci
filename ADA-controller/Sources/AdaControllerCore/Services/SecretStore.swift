// SecretStore.swift
// 密钥（relay token、额外环境变量值）的安全存储。
//
// 职责：
// - 定义 SecretStoring 协议，把敏感数据的读写与具体存储介质解耦；
// - KeychainSecretStore：基于 Security 框架的通用密码项（generic password），
//   service 固定为 com.ada-vinci.ADA-controller，账户名见 SecretAccounts；
// - InMemorySecretStore：进程内的线程安全实现，供单元测试与预览使用；
// - EnvironmentSecrets：额外环境变量的「值」整体编码为一个 JSON 对象存入
//   Keychain（account claude-environment），config.json 只保留键名
//   （设计文档 §6.8：环境的密钥绝不落盘明文）。
//
// 语义约定：
// - set(nil, account:) 删除该项；删除不存在的账户视为成功（幂等）；
// - get 对不存在的项返回 nil（errSecItemNotFound），其余钥匙串错误抛
//   SecretError.keychain(OSStatus)；
// - 单元测试绝不触碰真实钥匙串，只使用 InMemorySecretStore。

import Foundation
import Security

/// 密钥读写的错误类型（消息为中文且可操作）。
public enum SecretError: Error, Equatable, Sendable {
    /// 钥匙串 API 返回了非 errSecSuccess / errSecItemNotFound 的状态码。
    case keychain(OSStatus)
    /// 密钥数据内容不合法（如环境变量密钥的 JSON 损坏、数据非 UTF-8）。
    case invalid(String)
}

extension SecretError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .keychain(let status):
            // SecCopyErrorMessageString 为系统状态码提供可读描述；
            // 个别私有状态码可能没有描述，回落到通用文案。
            let detail = SecCopyErrorMessageString(status, nil) as String? ?? "未知错误"
            return "钥匙串操作失败（OSStatus \(status)）：\(detail)"
        case .invalid(let message):
            return message
        }
    }
}

/// 密钥存储抽象：按账户名读写字符串密钥。
/// 实现必须线程安全（协议要求 Sendable）。
public protocol SecretStoring: Sendable {
    /// 写入密钥；传入 nil 表示删除该账户（删除不存在的账户不报错）。
    func set(_ value: String?, account: String) throws
    /// 读取密钥；账户不存在时返回 nil。
    func get(account: String) throws -> String?
}

/// 钥匙串账户名常量，是与既有凭据（设计文档、导入功能）约定的固定值。
public enum SecretAccounts {
    /// relay 客户端 token。
    public static let clientToken = "client-token"
    /// 额外环境变量的值：整体为 JSON 对象的字符串（见 EnvironmentSecrets）。
    public static let claudeEnvironment = "claude-environment"
    /// 已导入的被控端 token：整体为 JSON 数组的字符串（见 MachineTokenStore）。
    public static let machineTokens = "machine-tokens"
    /// 一台直连机器的 SSH 密码；按机器 UUID 稳定生成。
    public static func directSSHPassword(id: UUID) -> String {
        "direct-ssh-password." + id.uuidString.lowercased()
    }
}

/// 基于钥匙串的密钥存储（generic password 条目）。
public struct KeychainSecretStore: SecretStoring {
    /// 钥匙串 service 标识，固定为应用的 bundle id。
    public static let service = "com.ada-vinci.ADA-controller"

    public init() {}

    /// 写入或删除密钥。
    /// - 已有条目：SecItemUpdate 仅更新数据，不触碰条目其他属性；
    /// - 不存在：SecItemAdd 新增，可访问性为 kSecAttrAccessibleAfterFirstUnlock
    ///   （设备首次解锁后即可访问，满足后台/登录项场景）；
    /// - value 为 nil：SecItemDelete 删除，条目本就不存在视为成功。
    public func set(_ value: String?, account: String) throws {
        if let value = value {
            let data = Data(value.utf8)
            let query = Self.baseQuery(account: account)
            let attributes: [String: Any] = [kSecValueData as String: data]
            let updateStatus = SecItemUpdate(query as CFDictionary,
                                             attributes as CFDictionary)
            switch updateStatus {
            case errSecSuccess:
                return
            case errSecItemNotFound:
                // 先更新后新增：条目不存在时补一次 SecItemAdd。
                var addQuery = query
                addQuery[kSecValueData as String] = data
                addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
                let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
                guard addStatus == errSecSuccess else {
                    throw SecretError.keychain(addStatus)
                }
            default:
                throw SecretError.keychain(updateStatus)
            }
        } else {
            let status = SecItemDelete(Self.baseQuery(account: account) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw SecretError.keychain(status)
            }
        }
    }

    /// 读取密钥；条目不存在返回 nil，其余错误上抛。
    public func get(account: String) throws -> String? {
        var query = Self.baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            // 条目存在但内容不是 UTF-8 字符串属于数据损坏，明确报错而不是
            // 静默返回乱码。
            guard let data = result as? Data,
                  let value = String(data: data, encoding: .utf8) else {
                throw SecretError.invalid(
                    "钥匙串中账户「\(account)」的数据不是有效的 UTF-8 字符串")
            }
            return value
        case errSecItemNotFound:
            return nil
        default:
            throw SecretError.keychain(status)
        }
    }

    /// 通用密码条目的定位条件：class + service + account。
    private static func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

/// 进程内内存密钥存储：供单元测试与预览使用，不写入磁盘或钥匙串。
/// 用 NSLock 保护字典；@unchecked Sendable 的依据是该锁覆盖了全部可变状态。
public final class InMemorySecretStore: SecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    public init() {}

    public func set(_ value: String?, account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        // 赋 nil 即从字典中移除该键，语义与钥匙串删除一致。
        storage[account] = value
    }

    public func get(account: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[account]
    }
}

/// 额外环境变量的「值」集合的 JSON 编解码。
/// 编码结果整体作为单个字符串存入 Keychain（account claude-environment），
/// 键按字典序排序，保证同样的内容得到稳定的表示，便于比较与排查。
public enum EnvironmentSecrets {
    /// 编码为键名排序的 JSON 对象字符串。
    public static func encode(_ secrets: [String: String]) throws -> String {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(secrets)
            guard let json = String(data: data, encoding: .utf8) else {
                throw SecretError.invalid("环境变量密钥 JSON 编码失败：输出不是有效的 UTF-8")
            }
            return json
        } catch let error as SecretError {
            throw error
        } catch {
            throw SecretError.invalid(
                "环境变量密钥 JSON 编码失败：\(error.localizedDescription)")
        }
    }

    /// 解析 JSON 对象；非法 JSON、顶层非对象、值非字符串一律拒绝并给出中文错误。
    public static func decode(_ json: String) throws -> [String: String] {
        guard let data = json.data(using: .utf8) else {
            throw SecretError.invalid(
                "环境变量密钥 JSON 无效：文本不是有效的 UTF-8，应为 {\"键\":\"值\"} 形式的 JSON 对象")
        }
        do {
            return try JSONDecoder().decode([String: String].self, from: data)
        } catch {
            throw SecretError.invalid(
                "环境变量密钥 JSON 无效：应为 {\"键\":\"值\"} 形式的 JSON 对象，"
                + "且所有值均为字符串（\(error.localizedDescription)）")
        }
    }
}
