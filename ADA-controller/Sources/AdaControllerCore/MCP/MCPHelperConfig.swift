// MCPHelperConfig.swift
// ada-mcp helper 的启动配置。
//
// 职责：读取 App 在启动 claude 之前写入的 helper 配置文件（JSON，0600）。
// 字段：
// - relayURL / clientToken / machines：relay 绑定（与既有约定一致）；
// - directMachines / approvalSocket：直连机器的稳定身份与本机审批通道。
//
// 安全与校验：
// - 直连条目只含 id/name，绝不包含密码或私钥；
// - 有 relay 机器时必须有合法 relayURL 与非空 clientToken（既有行为）；
// - 纯直连（machines 为空）允许 relay 凭据为空，但必须提供 approvalSocket；
// - 机器名在两类之间全局唯一；密码绝不进入错误消息。

import Foundation

/// helper 配置中的直连机器身份（不含任何凭据）。
public struct HelperDirectMachine: Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    /// 主机名或 IP（可选，仅用于 machine 参数别名匹配，不参与审批身份）。
    public var host: String?

    public init(id: UUID, name: String, host: String? = nil) {
        self.id = id
        self.name = name
        self.host = host
    }
}

/// helper 配置加载失败的错误类型。
public enum MCPHelperConfigError: Error, Equatable, Sendable {
    /// 配置文件不存在；helper CLI 据此以退出码 2 结束。
    case missing(URL)
    /// 文件存在但读取失败（目录、权限或 IO 错误）。
    case unreadable(URL)
    /// JSON 解析失败或字段校验失败（消息为中文，绝不含 token/密码值）。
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
    /// relay 地址，例如 wss://relay.example.com；纯直连时可为空。
    public var relayURL: String
    /// relay client token（敏感值：不得出现在任何日志/错误消息中）；纯直连时可为空。
    public var clientToken: String
    /// relay 被控机器路由名清单，例如 ["win-pc"]。
    public var machines: [String]
    /// 已导入的被控端 token SHA-256（与 App 的可见性授权一致）；旧配置缺省为空。
    public var machineTokenHashes: [String]
    /// 直连机器的稳定身份；helper 只能按身份申请审批，不能自行执行。
    public var directMachines: [HelperDirectMachine]
    /// 本会话的 Unix domain socket 路径（App 侧审批通道）。
    public var approvalSocket: String?
    /// 中继远程工具是否逐次经 App 审批（Hermes + 远程工具逐次确认时开启）。
    public var requireRelayApproval: Bool
    /// 本会话绑定机器的展示别名（规范机器标识 → 别名），供 machine 参数解析。
    public var machineAliases: [String: String]

    public init(relayURL: String = "",
                clientToken: String = "",
                machines: [String] = [],
                machineTokenHashes: [String] = [],
                directMachines: [HelperDirectMachine] = [],
                approvalSocket: String? = nil,
                requireRelayApproval: Bool = false,
                machineAliases: [String: String] = [:]) {
        self.relayURL = relayURL
        self.clientToken = clientToken
        self.machines = machines
        self.machineTokenHashes = machineTokenHashes
        self.directMachines = directMachines
        self.approvalSocket = approvalSocket
        self.requireRelayApproval = requireRelayApproval
        self.machineAliases = machineAliases
    }

    // MARK: - Codable

    private enum CodingKeys: String, CodingKey {
        case relayURL, clientToken, machines, machineTokenHashes, directMachines, approvalSocket
        case requireRelayApproval, machineAliases
    }

    /// 旧配置可缺省直连字段；有 relay 机器时 clientToken 键缺失仍按解析失败处理
    /// （与历史契约一致）。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        relayURL = try container.decodeIfPresent(String.self, forKey: .relayURL) ?? ""
        machines = try container.decodeIfPresent([String].self, forKey: .machines) ?? []
        if !machines.isEmpty, !container.contains(.clientToken) {
            throw DecodingError.keyNotFound(
                CodingKeys.clientToken,
                DecodingError.Context(codingPath: decoder.codingPath,
                                      debugDescription: "缺少 clientToken"))
        }
        clientToken = try container.decodeIfPresent(String.self, forKey: .clientToken) ?? ""
        machineTokenHashes = try container.decodeIfPresent([String].self,
                                                          forKey: .machineTokenHashes) ?? []
        directMachines = try container.decodeIfPresent([HelperDirectMachine].self,
                                                       forKey: .directMachines) ?? []
        approvalSocket = try container.decodeIfPresent(String.self, forKey: .approvalSocket)
        requireRelayApproval = try container.decodeIfPresent(Bool.self,
                                                             forKey: .requireRelayApproval) ?? false
        machineAliases = try container.decodeIfPresent([String: String].self,
                                                       forKey: .machineAliases) ?? [:]
    }

    /// 纯 relay 配置只写固定字段；直连字段仅在非空时出现。
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(relayURL, forKey: .relayURL)
        try container.encode(clientToken, forKey: .clientToken)
        try container.encode(machines, forKey: .machines)
        try container.encode(machineTokenHashes, forKey: .machineTokenHashes)
        if !directMachines.isEmpty {
            try container.encode(directMachines, forKey: .directMachines)
        }
        if let approvalSocket, !approvalSocket.isEmpty {
            try container.encode(approvalSocket, forKey: .approvalSocket)
        }
        if requireRelayApproval {
            try container.encode(true, forKey: .requireRelayApproval)
        }
        if !machineAliases.isEmpty {
            try container.encode(machineAliases, forKey: .machineAliases)
        }
    }

    /// 从文件加载并校验 helper 配置。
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
    /// 消息中只出现 relayURL、机器名与字段名，绝不出现 clientToken 的值。
    private static func normalized(_ config: MCPHelperConfig) throws -> MCPHelperConfig {
        let relayURL = config.relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let clientToken = config.clientToken.trimmingCharacters(in: .whitespacesAndNewlines)

        var seenNames = Set<String>()
        let machines = try config.machines.enumerated().map { index, raw -> String in
            let machine = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !machine.isEmpty else {
                throw MCPHelperConfigError.invalid(
                    "machines 第 \(index + 1) 项为空：机器名去除首尾空白后必须非空"
                    + "（例如 win-pc）")
            }
            guard seenNames.insert(machine).inserted else {
                throw MCPHelperConfigError.invalid(
                    "machines 存在重复项：「\(machine)」，请删除重复的机器名")
            }
            return machine
        }

        var seenIDs = Set<UUID>()
        let directMachines = try config.directMachines.enumerated().map { index, raw -> HelperDirectMachine in
            let name = raw.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                throw MCPHelperConfigError.invalid(
                    "directMachines 第 \(index + 1) 项名称为空：去除首尾空白后必须非空")
            }
            guard seenIDs.insert(raw.id).inserted else {
                throw MCPHelperConfigError.invalid(
                    "directMachines 存在重复 UUID：机器标识必须唯一")
            }
            guard seenNames.insert(name).inserted else {
                throw MCPHelperConfigError.invalid(
                    "directMachines 存在重复项：「\(name)」，与 relay 机器或另一台直连机器重名")
            }
            let host = raw.host?.trimmingCharacters(in: .whitespacesAndNewlines)
            return HelperDirectMachine(id: raw.id, name: name,
                                       host: host?.isEmpty == false ? host : nil)
        }

        let socket = config.approvalSocket?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let approvalSocket = (socket?.isEmpty == false) ? socket : nil

        // 别名只是额外的 machine 参数解析入口：非法项直接丢弃，不阻止 helper 启动。
        var machineAliases: [String: String] = [:]
        for (rawKey, rawAlias) in config.machineAliases {
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let alias = rawAlias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !alias.isEmpty,
                  MachineAliases.validationError(alias) == nil else { continue }
            machineAliases[key] = alias
        }

        let directOnly = machines.isEmpty && !directMachines.isEmpty
        if !directOnly {
            try validateRelayURL(relayURL, raw: config.relayURL)
            guard !clientToken.isEmpty else {
                throw MCPHelperConfigError.invalid(
                    "clientToken 不能为空：请在 helper 配置中填写有效的 client token")
            }
        } else if !relayURL.isEmpty {
            try validateRelayURL(relayURL, raw: config.relayURL)
        }

        if !directMachines.isEmpty, approvalSocket == nil {
            throw MCPHelperConfigError.invalid(
                "directMachines 非空时必须提供 approvalSocket（本会话审批通道），"
                + "当前为空")
        }
        if config.requireRelayApproval, approvalSocket == nil {
            throw MCPHelperConfigError.invalid(
                "requireRelayApproval 为 true 时必须提供 approvalSocket（本会话审批通道），"
                + "当前为空")
        }

        return MCPHelperConfig(relayURL: relayURL,
                               clientToken: clientToken,
                               machines: machines,
                               machineTokenHashes: config.machineTokenHashes,
                               directMachines: directMachines,
                               approvalSocket: approvalSocket,
                               requireRelayApproval: config.requireRelayApproval,
                               machineAliases: machineAliases)
    }

    private static func validateRelayURL(_ relayURL: String, raw: String) throws {
        guard let url = URL(string: relayURL),
              let scheme = url.scheme?.lowercased(),
              relaySchemes.contains(scheme) else {
            throw MCPHelperConfigError.invalid(
                "relayURL 无效：「\(raw)」。仅支持 http、https、ws、wss 协议，"
                + "例如 wss://relay.example.com")
        }
        guard url.host?.isEmpty == false else {
            throw MCPHelperConfigError.invalid(
                "relayURL 缺少主机名：「\(raw)」。示例：wss://relay.example.com")
        }
        // 与 App 侧一致：Bearer client token 会随请求发送，明文协议只允许回环地址。
        if scheme == "http" || scheme == "ws",
           !ConfigStore.isLoopbackHost(url.host ?? "") {
            throw MCPHelperConfigError.invalid(
                "relayURL 使用明文 \(scheme):// 时只允许本机回环地址；"
                + "远程 relay 请改用 wss:// 或 https://")
        }
    }
}
