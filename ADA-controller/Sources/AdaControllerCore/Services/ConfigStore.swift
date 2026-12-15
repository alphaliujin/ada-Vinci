// ConfigStore.swift
// 非敏感配置的持久化存储。
//
// 职责：读写 ~/Library/Application Support/ADA-controller/config.json
// （位置由调用方注入，通常为 AppPaths.configURL），加载时校验文件权限与
// 内容合法性，保存时先校验再原子写入。
//
// 安全约定（设计文档 §6.8）：
// - 目录 0700、文件 0600；
// - load() 拒绝组/其他用户可访问的配置文件（mode & 0o077 != 0）并给出
//   chmod 600 修复提示；
// - 非法配置不会落盘：save() 先执行 validate(_:)。
//
// 错误统一映射为 ConfigError，消息为中文且可操作。

import Foundation

/// 配置读写的错误类型。
public enum ConfigError: Error, Equatable, Sendable {
    /// 配置文件不存在；loadOrDefault() 只对这种错误回落到默认配置。
    case missing(URL)
    /// 文件系统读写失败（消息包含路径与底层原因）。
    case io(String)
    /// 内容或权限不合法（消息为中文，包含修复提示）。
    case invalid(String)
}

extension ConfigError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .missing(let url):
            return "配置文件不存在：\(url.path)（首次启动将使用默认配置）"
        case .io(let message), .invalid(let message):
            return message
        }
    }
}

/// 基于单个 JSON 文件的配置存储。
public struct ConfigStore: Sendable {
    /// 配置文件位置（通常为 AppPaths.configURL，测试可指向任意路径）。
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// 加载并校验配置。
    /// - 文件不存在：抛 ConfigError.missing；
    /// - 文件权限过宽或 JSON/校验失败：抛 ConfigError.invalid；
    /// - 读取失败：抛 ConfigError.io。
    public func load() throws -> AppConfig {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ConfigError.missing(url)
        }
        try checkPermissions()
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ConfigError.io("读取配置文件失败：\(url.path)：\(error.localizedDescription)")
        }
        let config: AppConfig
        do {
            config = try JSONDecoder().decode(AppConfig.self, from: data)
        } catch {
            throw ConfigError.invalid(
                "配置文件 JSON 解析失败：\(url.path)：\(error.localizedDescription)")
        }
        try Self.validate(config)
        return config
    }

    /// 加载配置；仅当文件不存在时返回默认配置，其余错误（权限、内容、
    /// IO）照常抛出，避免默认值掩盖真实问题。
    public func loadOrDefault() throws -> AppConfig {
        do {
            return try load()
        } catch ConfigError.missing(_) {
            return AppConfig()
        }
    }

    /// 校验后保存配置：父目录 0700、原子写入、文件 0600。
    public func save(_ config: AppConfig) throws {
        try Self.validate(config)
        let data: Data
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            data = try encoder.encode(config)
        } catch {
            throw ConfigError.io("配置序列化失败：\(error.localizedDescription)")
        }
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory,
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            // createDirectory 不会修改已存在目录的权限，显式收紧为 0700。
            try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                                  ofItemAtPath: directory.path)
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                  ofItemAtPath: url.path)
        } catch {
            throw ConfigError.io("保存配置文件失败：\(url.path)：\(error.localizedDescription)")
        }
    }

    /// 校验配置内容，失败抛 ConfigError.invalid（中文、可操作）。
    public static func validate(_ config: AppConfig) throws {
        try validateRelayURL(config.relayURL)
        let relayNames = try validateMachines(config.machines)
        try validateDirectMachines(config.directMachines, relayNames: relayNames)
        try validateEffort(config.effort)
        try validateWorkspacePath(config.workspacePath)
        try validateSessionLogPath(config.sessionLogPath)
        try validateMachineAliases(config.machineAliases)
    }

    // MARK: - 私有实现

    private static let relaySchemes: Set<String> = ["http", "https", "ws", "wss"]
    /// 明文传输协议：仅允许指向本机回环，避免 client token 明文过网。
    private static let cleartextRelaySchemes: Set<String> = ["http", "ws"]
    private static let loopbackHosts: Set<String> = ["localhost", "127.0.0.1", "::1"]
    private static let allowedEfforts: Set<String> = ["low", "medium", "high", "xhigh", "max"]

    /// 拒绝组/其他用户可访问的配置文件（mode & 0o077 != 0）。
    private func checkPermissions() throws {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch {
            throw ConfigError.io(
                "读取配置文件权限失败：\(url.path)：\(error.localizedDescription)")
        }
        let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        guard mode & 0o077 == 0 else {
            throw ConfigError.invalid(
                "配置文件权限过于宽松（当前 \(String(format: "%03o", mode & 0o777))，"
                + "同组或其他用户可访问）：请执行 chmod 600 \"\(url.path)\" 后重试")
        }
    }

    /// relayURL 必须是 http/https/ws/wss 且包含非空主机名；
    /// 明文 http/ws 仅允许本机回环地址。
    private static func validateRelayURL(_ relayURL: String) throws {
        let trimmed = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              relaySchemes.contains(scheme) else {
            throw ConfigError.invalid(
                "relayURL 无效：「\(relayURL)」。仅支持 http、https、ws、wss 协议，"
                + "例如 wss://relay.example.com")
        }
        guard let host = url.host, !host.isEmpty else {
            throw ConfigError.invalid(
                "relayURL 缺少主机名：「\(relayURL)」。示例：wss://relay.example.com")
        }
        // Bearer client token 会随请求发出：非回环地址禁用明文协议。
        if cleartextRelaySchemes.contains(scheme), !isLoopbackHost(host) {
            throw ConfigError.invalid(
                "relayURL 使用明文 \(scheme):// 时只允许本机回环地址"
                + "（localhost、127.0.0.1、::1）：远程 relay 请改用 wss:// 或 https://，"
                + "以免 client token 明文过网。当前主机：\(host)")
        }
    }

    /// 主机名是否为本机回环地址；兼容 URL.host 对 IPv6 返回的方括号形式。
    public static func isLoopbackHost(_ host: String) -> Bool {
        var value = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasPrefix("["), value.hasSuffix("]") {
            value = String(value.dropFirst().dropLast())
        }
        return loopbackHosts.contains(value)
    }

    /// 机器名去除首尾空白后必须非空且不重复（按去空白后的值比较）。
    /// 返回规范化后的名字集合，供直连机器的跨清单重名检查使用。
    @discardableResult
    private static func validateMachines(_ machines: [String]) throws -> Set<String> {
        var seen = Set<String>()
        for (index, machine) in machines.enumerated() {
            let name = machine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                throw ConfigError.invalid(
                    "machines 第 \(index + 1) 项为空：机器名去除首尾空白后必须非空"
                    + "（例如 win-pc）")
            }
            guard seen.insert(name).inserted else {
                throw ConfigError.invalid(
                    "machines 存在重复项：「\(name)」，请合并或删除重复的机器名")
            }
        }
        return seen
    }

    /// 直连机器的非敏感输入校验。名称与 relay 机器共用命名空间；
    /// host/user 不得以 `-` 开头或含控制字符，避免被 ssh 当作选项。
    private static func validateDirectMachines(_ machines: [DirectMachine],
                                               relayNames: Set<String>) throws {
        var seenIDs = Set<UUID>()
        var seenNames = relayNames
        for (index, machine) in machines.enumerated() {
            guard seenIDs.insert(machine.id).inserted else {
                throw ConfigError.invalid(
                    "直连机器第 \(index + 1) 台 UUID 重复：机器标识必须唯一")
            }
            let name = machine.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !containsControlCharacter(name) else {
                throw ConfigError.invalid(
                    "直连机器第 \(index + 1) 台的名称无效：去除首尾空白后必须非空且不含控制字符")
            }
            guard seenNames.insert(name).inserted else {
                throw ConfigError.invalid(
                    "直连机器名称重复：「\(name)」，与 relay 机器或另一台直连机器重名，"
                    + "请改用唯一名称")
            }
            try validateHost(machine.host, name: name)
            if let port = machine.port, !(1...65535).contains(port) {
                throw ConfigError.invalid(
                    "直连机器「\(name)」的 port 无效：必须在 1...65535 之间")
            }
            try validateUser(machine.user, machineName: name)
            try validateIdentityFile(machine.identityFile, machineName: name)
        }
    }

    private static let hostAllowed = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:%-[]")
    private static let userAllowed = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")

    private static func validateHost(_ host: String, name: String) throws {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("-"),
              trimmed.rangeOfCharacter(from: hostAllowed.inverted) == nil else {
            throw ConfigError.invalid(
                "直连机器「\(name)」的 host 无效：「\(host)」。"
                + "请填写主机名或 IP；不得以 - 开头，不得含空白或控制字符")
        }
    }

    private static func validateUser(_ user: String?, machineName: String) throws {
        guard let user else { return }
        let trimmed = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("-"),
              trimmed.rangeOfCharacter(from: userAllowed.inverted) == nil else {
            throw ConfigError.invalid(
                "直连机器「\(machineName)」的 user 无效：「\(user)」。"
                + "不得以 - 开头，不得含空白、控制字符或 @")
        }
    }

    private static func validateIdentityFile(_ path: String?, machineName: String) throws {
        guard let path else { return }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !containsControlCharacter(trimmed) else {
            throw ConfigError.invalid(
                "直连机器「\(machineName)」的 identityFile 无效：必须非空且不含控制字符")
        }
    }

    private static func containsControlCharacter(_ value: String) -> Bool {
        value.rangeOfCharacter(from: .controlCharacters) != nil
    }

    /// effort 为 nil 或 low/medium/high/xhigh/max 之一。
    private static func validateEffort(_ effort: String?) throws {
        guard let effort = effort else { return }
        let value = effort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard allowedEfforts.contains(value) else {
            throw ConfigError.invalid(
                "effort 无效：「\(effort)」。可选值为 low、medium、high、xhigh、max，"
                + "或留空使用默认")
        }
    }

    /// workspacePath 为 nil 或去空白后非空。
    private static func validateWorkspacePath(_ workspacePath: String?) throws {
        guard let workspacePath = workspacePath else { return }
        let value = workspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            throw ConfigError.invalid(
                "workspacePath 无效：路径去除首尾空白后不能为空，"
                + "请填写绝对路径或留空使用默认工作目录")
        }
    }

    /// sessionLogPath 为 nil（停用）或去空白后为非空绝对路径/`~` 开头且无控制字符。
    private static func validateSessionLogPath(_ path: String?) throws {
        guard let path else { return }
        let value = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            throw ConfigError.invalid(
                "sessionLogPath 无效：路径去除首尾空白后不能为空，"
                + "请填写绝对路径（/ 开头）或以 ~ 开头，留空则不启用会话日志")
        }
        guard !containsControlCharacter(value) else {
            throw ConfigError.invalid("sessionLogPath 无效：路径不能包含控制字符")
        }
        guard value.hasPrefix("/") || value.hasPrefix("~") else {
            throw ConfigError.invalid(
                "sessionLogPath 无效：「\(path)」必须是绝对路径（/ 开头）或以 ~ 开头，"
                + "例如 ~/Documents/ADA-logs")
        }
    }

    /// machineAliases：键（机器标识）与别名都必须非空、无控制字符；别名 ≤ 64 字符。
    private static func validateMachineAliases(_ aliases: [String: String]) throws {
        for (key, rawAlias) in aliases {
            let machine = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !machine.isEmpty, !containsControlCharacter(machine) else {
                throw ConfigError.invalid(
                    "machineAliases 含非法机器标识：「\(key)」。机器标识必须非空且不含控制字符")
            }
            if let error = MachineAliases.validationError(rawAlias) {
                throw ConfigError.invalid(
                    "machineAliases 中机器「\(machine)」的别名无效：\(error)")
            }
        }
    }
}
