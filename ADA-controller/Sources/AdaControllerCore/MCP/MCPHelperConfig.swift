// MCPHelperConfig.swift
// ada-mcp helper 的启动配置。
//
// 职责：读取 App 在启动 claude 之前写入的 helper 配置文件（JSON，0600），
// 包含 relay 地址、client token 与机器清单；加载时完成规范化与校验，
// 失败时抛出 MCPHelperConfigError（中文、可操作的消息）。
//
// 约定（设计文档 §6.6 / 任务 8 的 MCPConfigBuilder.helperConfig 按同一结构生成）：
// - 字段名固定为 relayURL / clientToken / machines；
// - relayURL 仅支持 http/https/ws/wss 且必须带主机名；
// - clientToken 去首尾空白后非空，helper 绝不把它写入日志或错误消息；
// - machines 逐项去首尾空白后非空且唯一，加载结果返回规范化后的值；
//   空清单合法（用户尚未配置被控机器时 helper 仍应能启动）；
// - 不校验文件权限：文件由 App 以 0600 写入，helper 只负责读取。

import Foundation

/// helper 配置加载失败的错误类型。
public enum MCPHelperConfigError: Error, Equatable, Sendable {
    /// 配置文件不存在；helper CLI 据此以退出码 2 结束。
    case missing(URL)
    /// 文件存在但读取失败（目录、权限或 IO 错误）。
    case unreadable(URL)
    /// JSON 解析失败或字段校验失败（消息为中文，绝不含 token 值）。
    case invalid(String)
}

extension MCPHelperConfigError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .missing(let url):
            return "helper 配置文件不存在：\(url.path)"
        case .unreadable(let url):
            return "helper 配置文件读取失败：\(url.path)"
        case .invalid(let message):
            return message
        }
    }
}

/// ada-mcp helper 的启动配置（与 App 写入的 helper 配置文件一一对应）。
public struct MCPHelperConfig: Codable, Equatable, Sendable {
    /// relay 地址，例如 wss://relay.example.com。
    public var relayURL: String
    /// relay client token（敏感值：不得出现在任何日志/错误消息中）。
    public var clientToken: String
    /// 被控机器路由名清单，例如 ["win-pc", "mac-mini"]。
    public var machines: [String]

    public init(relayURL: String, clientToken: String, machines: [String]) {
        self.relayURL = relayURL
        self.clientToken = clientToken
        self.machines = machines
    }

    /// 从文件加载并校验 helper 配置。
    ///
    /// - 文件不存在：抛 `.missing`；
    /// - 读取失败：抛 `.unreadable`；
    /// - JSON/字段校验失败：抛 `.invalid`（中文消息）。
    ///
    /// 返回值已规范化：relayURL、clientToken 与机器名均去除首尾空白。
    public static func load(from url: URL) throws -> MCPHelperConfig {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MCPHelperConfigError.missing(url)
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw MCPHelperConfigError.unreadable(url)
        }
        let decoded: MCPHelperConfig
        do {
            decoded = try JSONDecoder().decode(MCPHelperConfig.self, from: data)
        } catch {
            throw MCPHelperConfigError.invalid(
                "helper 配置文件 JSON 解析失败：\(url.path)：\(error.localizedDescription)")
        }
        return try normalized(decoded)
    }

    // MARK: - 私有实现

    private static let relaySchemes: Set<String> = ["http", "https", "ws", "wss"]

    /// 规范化（去首尾空白）并校验字段；校验失败抛 `.invalid`。
    /// 消息中只出现 relayURL 与机器名，绝不出现 clientToken 的值。
    private static func normalized(_ config: MCPHelperConfig) throws -> MCPHelperConfig {
        let relayURL = config.relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: relayURL),
              let scheme = url.scheme?.lowercased(),
              relaySchemes.contains(scheme) else {
            throw MCPHelperConfigError.invalid(
                "relayURL 无效：「\(config.relayURL)」。仅支持 http、https、ws、wss 协议，"
                + "例如 wss://relay.example.com")
        }
        guard url.host?.isEmpty == false else {
            throw MCPHelperConfigError.invalid(
                "relayURL 缺少主机名：「\(config.relayURL)」。示例：wss://relay.example.com")
        }

        let clientToken = config.clientToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientToken.isEmpty else {
            throw MCPHelperConfigError.invalid(
                "clientToken 不能为空：请在 helper 配置中填写有效的 client token")
        }

        var seen = Set<String>()
        let machines = config.machines.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for (index, machine) in machines.enumerated() {
            guard !machine.isEmpty else {
                throw MCPHelperConfigError.invalid(
                    "machines 第 \(index + 1) 项为空：机器名去除首尾空白后必须非空"
                    + "（例如 win-pc）")
            }
            guard seen.insert(machine).inserted else {
                throw MCPHelperConfigError.invalid(
                    "machines 存在重复项：「\(machine)」，请删除重复的机器名")
            }
        }

        return MCPHelperConfig(relayURL: relayURL,
                               clientToken: clientToken,
                               machines: machines)
    }
}
