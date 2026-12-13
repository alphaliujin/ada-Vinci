// ConfigImporter.swift
// 从既有 ada Vinci 配置只读导入 relay 地址、机器清单与 client token。
//
// 职责：为设置界面提供两个导入器，把历史应用留下的配置读成统一的
// ImportedConfig，由 UI 预填后经 ConfigStore 校验保存：
// - fromAdaLocal(url:)：解析 AdaLocal 的 config.json（JSON 对象），
//   读取 relayURL（字符串）、machines（字符串数组，忽略非字符串项）、
//   clientToken（字符串）与 machineTokens（原始被控端 token 数组，
//   只保留字符串并去空白，格式由 Keychain 迁移时校验）；
// - fromCredentials(url:)：解析 ada-vinci 的 relay-credentials.txt
//   （key: value 行），只取 client_token，忽略 admin_token、机器 token
//   与无冒号的无键行。
//
// 约定：
// - 导入器只读文件、不改动原文件，也不校验 relayURL（校验由 ConfigStore
//   负责，导入层保持宽松，避免旧配置的细枝末节阻止用户先看到数据）；
// - 任何错误消息都为中文且可操作，绝不包含 token 值（本模块的报错路径
//   不拼接内容片段，只带文件路径与原因）；
// - 默认路径按约定展开 ~；单元测试通过 url 参数指向临时夹具，
//   绝不读取真实用户文件。

import Foundation

/// 配置导入的错误类型。
public enum ConfigImporterError: Error, Equatable, Sendable {
    /// 要导入的文件不存在。
    case missing(URL)
    /// 文件存在但无法读取（如权限不足、是目录等）。
    case unreadable(URL)
    /// 文件内容不合法；String 为中文原因（不含任何 token 值）。
    case invalid(URL, String)
}

extension ConfigImporterError: LocalizedError {
    /// 与 message 一致，界面可直接展示。
    public var errorDescription: String? { message }

    /// 中文、可操作的用户可读消息。
    public var message: String {
        switch self {
        case .missing(let url):
            return "要导入的文件不存在：\(url.path)。请确认路径是否正确，或先在原应用中创建该配置"
        case .unreadable(let url):
            return "无法读取要导入的文件：\(url.path)。请检查文件权限（例如 chmod 600）后重试"
        case .invalid(let url, let reason):
            return "导入文件内容无效：\(url.path)：\(reason)"
        }
    }
}

/// 导入结果：字段缺失时 relayURL/clientToken 为 nil、machines 为空数组。
/// 纯值类型，供设置界面预填表单；relayURL 等值是否合法由 ConfigStore 校验。
public struct ImportedConfig: Equatable, Sendable {
    /// relay 服务地址；来源文件未提供时为 nil。
    public var relayURL: String?
    /// 被控机器路由名清单；来源文件未提供时为空数组。
    public var machines: [String]
    /// relay 客户端 token；来源文件未提供时为 nil。
    public var clientToken: String?
    /// AdaLocal 迁移来的被控端原始 token；来源未提供时为空数组。
    /// 只允许写入 Keychain，绝不进入配置或日志。
    public var machineTokens: [String]

    public init(relayURL: String? = nil,
                machines: [String] = [],
                clientToken: String? = nil,
                machineTokens: [String] = []) {
        self.relayURL = relayURL
        self.machines = machines
        self.clientToken = clientToken
        self.machineTokens = machineTokens
    }
}

/// 既有 ada Vinci 配置的只读导入器。
public enum ConfigImporter {

    // MARK: - 默认路径

    /// AdaLocal 配置文件：~/Library/Application Support/AdaLocal/config.json。
    public static var defaultAdaLocalURL: URL {
        URL(fileURLWithPath: NSString(string: "~/Library/Application Support/AdaLocal/config.json")
            .expandingTildeInPath)
    }

    /// ada-vinci 凭据文件：~/.config/ada-vinci/relay-credentials.txt。
    public static var defaultCredentialsURL: URL {
        URL(fileURLWithPath: NSString(string: "~/.config/ada-vinci/relay-credentials.txt")
            .expandingTildeInPath)
    }

    // MARK: - AdaLocal config.json

    /// 从 AdaLocal 的 config.json 导入 relayURL、machines、clientToken 与 machineTokens。
    ///
    /// 解析规则：
    /// - 顶层必须是 JSON 对象，否则抛 .invalid；
    /// - 各字段独立：字段缺失或类型不符时对应输出为 nil/空数组，
    ///   不影响其他字段；数组中的非字符串项被忽略；
    /// - 字符串字段去除首尾空白；这里不校验 relayURL 的协议与主机名。
    public static func fromAdaLocal(url: URL = defaultAdaLocalURL) throws -> ImportedConfig {
        let data = try readData(at: url)

        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            // 只汇报解析失败的底层描述，不拼接原文内容（避免把 token 带入错误消息）。
            throw ConfigImporterError.invalid(
                url, "JSON 解析失败：\(error.localizedDescription)")
        }
        guard let json = object as? [String: Any] else {
            throw ConfigImporterError.invalid(url, "顶层必须是 JSON 对象（{ ... }）")
        }

        let relayURL = (json["relayURL"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // 机器数组可能混入数字、null 等非字符串项（手写或旧版本遗留），
        // 逐项 as? String 过滤掉，而不是让整个导入失败。
        let machines = (json["machines"] as? [Any])?
            .compactMap { $0 as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? []
        let clientToken = (json["clientToken"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // 与 machines 一样逐项过滤非字符串项；token 格式由 Keychain 迁移时校验。
        let machineTokens = (json["machineTokens"] as? [Any])?
            .compactMap { $0 as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? []

        return ImportedConfig(relayURL: relayURL, machines: machines,
                              clientToken: clientToken, machineTokens: machineTokens)
    }

    // MARK: - ada-vinci 凭据文件

    /// 从 ada-vinci 的 relay-credentials.txt 导入 client token。
    ///
    /// 文件格式为每行 `key: value` 或 `key = value`（真实部署文件使用等号）：
    /// - 以 `#` 开头的注释行与空行直接跳过；
    /// - 只按第一个分隔符（冒号或等号）切分，value 中允许再出现分隔符；
    /// - 键去除首尾空白后精确匹配（区分大小写）client_token；
    ///   admin_token 与 <机器> token 等其余键一律忽略（最小权限，
    ///   控制端只需要 client token）；
    /// - 返回的 machines 为空、relayURL 为 nil（该文件不提供这两项）。
    public static func fromCredentials(url: URL = defaultCredentialsURL) throws -> ImportedConfig {
        let data = try readData(at: url)
        guard let text = String(data: data, encoding: .utf8) else {
            throw ConfigImporterError.invalid(url, "文件不是有效的 UTF-8 文本")
        }

        var clientToken: String?
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            // 注释行（真实文件首行形如 "# ada-relay @ ..."）不是键值对。
            guard !line.hasPrefix("#") else { continue }
            // 兼容两种分隔符：早期文档写冒号，实际部署文件用等号。
            guard let separator = line.firstIndex(where: { $0 == ":" || $0 == "=" }) else {
                continue
            }
            let key = String(line[..<separator]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard key == "client_token" else { continue }
            // 只在第一个分隔符处切分：token 本身可能包含冒号或等号。
            clientToken = String(line[line.index(after: separator)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ImportedConfig(relayURL: nil, machines: [], clientToken: clientToken)
    }

    // MARK: - 私有实现

    /// 读取文件字节：不存在抛 .missing，读取失败抛 .unreadable。
    /// 文件内容与读取错误详情都不进入消息，避免意外泄漏敏感内容。
    private static func readData(at url: URL) throws -> Data {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ConfigImporterError.missing(url)
        }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw ConfigImporterError.unreadable(url)
        }
    }
}
