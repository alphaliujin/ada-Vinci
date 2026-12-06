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
        try validateMachines(config.machines)
        try validateEffort(config.effort)
        try validateWorkspacePath(config.workspacePath)
    }

    // MARK: - 私有实现

    private static let relaySchemes: Set<String> = ["http", "https", "ws", "wss"]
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

    /// relayURL 必须是 http/https/ws/wss 且包含非空主机名。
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
    }

    /// 机器名去除首尾空白后必须非空且不重复（按去空白后的值比较）。
    private static func validateMachines(_ machines: [String]) throws {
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
}
