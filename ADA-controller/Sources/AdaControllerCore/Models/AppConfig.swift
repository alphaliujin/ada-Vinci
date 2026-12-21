// AppConfig.swift
// 非敏感配置的数据模型。
//
// 职责：描述 ADA-controller 的可持久化配置（relay 地址、被控机器清单、
// Claude 启动参数、权限模式、环境变量、工作目录等），并负责 JSON 编解码。
//
// 设计要点：
// - init(from:) 对每个字段使用 decodeIfPresent，字段缺失时回落到文档化
//   默认值，因此旧版本或手写的部分 JSON 可以直接加载；
// - 编解码显式实现：环境变量只持久化键名（environmentKeys，排序后），
//   值绝不写入 config.json（设计文档 §6.8），运行期由 Keychain 注入；
// - 纯值类型：无 I/O、无 UI；校验规则见 ConfigStore.validate(_:)。

import Foundation

/// 权限模式：对应 claude CLI 的 --permission-mode 语义。
public enum PermissionMode: String, Codable, Sendable, CaseIterable {
    /// 每次敏感工具调用都向用户确认（映射 CLI 的 manual）。
    case ask
    /// CLI 自身的安全判定自动批准常规操作（映射 CLI 的 auto）。
    case auto
    /// 自动接受文件编辑，其余敏感操作仍需确认。
    case acceptEdits
    /// 全部放行（映射 CLI 的 bypassPermissions），仅建议在受控环境使用。
    case bypass

    /// 映射为 claude CLI `--permission-mode` 与控制通道 `set_permission_mode`
    /// 共用的取值（ask→manual、auto→auto、acceptEdits→acceptEdits、
    /// bypass→bypassPermissions）。
    public var cliValue: String {
        switch self {
        case .ask:
            return "manual"
        case .auto:
            return "auto"
        case .acceptEdits:
            return "acceptEdits"
        case .bypass:
            return "bypassPermissions"
        }
    }
}

/// ADA-controller 的非敏感配置。
public struct AppConfig: Codable, Equatable, Sendable {
    /// relayURL 的默认值（与设计文档及 AdaLocal 的历史默认一致）。
    public static let defaultRelayURL = "wss://relay.zaowu.team"

    /// relay 服务地址，默认 wss://relay.zaowu.team。
    public var relayURL: String
    /// 被控机器路由名清单，如 ["win-pc"]；去空白后不得为空或重复。
    public var machines: [String]
    /// 通过 SSH 直连的被控机器（不含密码）；旧配置缺省为空数组。
    public var directMachines: [DirectMachine]
    /// claude 可执行文件路径；nil 表示按 BinaryLocator 的顺序自动发现。
    public var claudeBinaryPath: String?
    /// 模型名（sonnet/opus/haiku/fable 等）；nil 表示使用 CLI 默认。
    public var model: String?
    /// 思考强度：nil/low/medium/high/xhigh/max。
    public var effort: String?
    /// 自定义 agent 名称（claude --agent）；nil 表示使用 CLI 默认或用户设置。
    public var agent: String?
    /// 权限模式；控制端调用 CLI 时固定使用 bypassPermissions（此字段保留兼容旧配置）。
    public var permissionMode: PermissionMode
    /// 远程 MCP 工具是否逐次要求确认；默认 false（自动放行）。
    public var remoteToolsRequireApproval: Bool
    /// 传给 claude 的额外环境变量（运行期字典）。
    /// 持久化时只写键名（environmentKeys），值只从 Keychain 读取，绝不落盘。
    public var environment: [String: String]
    /// 追加到系统提示末尾的自定义内容。
    public var customSystemPrompt: String?
    /// 是否继承 ~/.claude 用户配置；默认 true（由 CLI 自行读取）。
    public var inheritUserSettings: Bool
    /// claude 会话工作目录；nil 表示使用 AppPaths.workspaceURL。
    public var workspacePath: String?
    /// 会话日志根目录；nil 或空白表示不启用会话日志。
    public var sessionLogPath: String?
    /// 被控机器别名：机器标识（路由键）→ 显示别名；旧配置缺省为空。
    public var machineAliases: [String: String]
    /// 新建会话时默认选择的智能体；旧配置缺省 Claude。
    public var defaultAgent: AgentKind
    /// hermes-acp 可执行文件路径；nil 表示按 HermesBinaryLocator 顺序自动发现。
    public var hermesBinaryPath: String?

    /// 构造配置；所有参数都有默认值，调用方只需覆盖关心的字段。
    public init(relayURL: String = AppConfig.defaultRelayURL,
                machines: [String] = [],
                directMachines: [DirectMachine] = [],
                claudeBinaryPath: String? = nil,
                model: String? = nil,
                effort: String? = nil,
                agent: String? = nil,
                permissionMode: PermissionMode = .bypass,
                remoteToolsRequireApproval: Bool = false,
                environment: [String: String] = [:],
                customSystemPrompt: String? = nil,
                inheritUserSettings: Bool = true,
                workspacePath: String? = nil,
                sessionLogPath: String? = nil,
                machineAliases: [String: String] = [:],
                defaultAgent: AgentKind = .claude,
                hermesBinaryPath: String? = nil) {
        self.relayURL = relayURL
        self.machines = machines
        self.directMachines = directMachines
        self.claudeBinaryPath = claudeBinaryPath
        self.model = model
        self.effort = effort
        self.agent = agent
        self.permissionMode = permissionMode
        self.remoteToolsRequireApproval = remoteToolsRequireApproval
        self.environment = environment
        self.customSystemPrompt = customSystemPrompt
        self.inheritUserSettings = inheritUserSettings
        self.workspacePath = workspacePath
        self.sessionLogPath = sessionLogPath
        self.machineAliases = machineAliases
        self.defaultAgent = defaultAgent
        self.hermesBinaryPath = hermesBinaryPath
    }

    private enum CodingKeys: String, CodingKey {
        case relayURL, machines, directMachines, claudeBinaryPath, model, effort, agent
        case permissionMode
        case remoteToolsRequireApproval
        /// 仅键名；环境变量的值不写入配置文件（设计文档 §6.8）。
        case environmentKeys
        case customSystemPrompt
        case inheritUserSettings, workspacePath, sessionLogPath, machineAliases
        case defaultAgent, hermesBinaryPath
    }

    /// 自定义解码：字段缺失时使用文档化默认值，兼容部分/旧版 JSON。
    /// 环境变量只读取键名，值一律置为空串，运行期再由 Keychain 注入；
    /// 不兼容旧的 environment 对象（值从不来自磁盘）。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        relayURL = try container.decodeIfPresent(String.self, forKey: .relayURL)
            ?? Self.defaultRelayURL
        machines = try container.decodeIfPresent([String].self, forKey: .machines) ?? []
        directMachines = try container.decodeIfPresent([DirectMachine].self,
                                                       forKey: .directMachines) ?? []
        claudeBinaryPath = try container.decodeIfPresent(String.self, forKey: .claudeBinaryPath)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        effort = try container.decodeIfPresent(String.self, forKey: .effort)
        agent = try container.decodeIfPresent(String.self, forKey: .agent)
        permissionMode = try container.decodeIfPresent(PermissionMode.self,
                                                       forKey: .permissionMode) ?? .bypass
        remoteToolsRequireApproval = try container.decodeIfPresent(
            Bool.self, forKey: .remoteToolsRequireApproval) ?? false
        let environmentKeys = try container.decodeIfPresent([String].self,
                                                            forKey: .environmentKeys) ?? []
        // 用 reduce 而不是 Dictionary(uniqueKeysWithValues:)，避免手写配置中
        // 重复键导致运行时崩溃。
        environment = environmentKeys.reduce(into: [:]) { result, key in
            result[key] = ""
        }
        customSystemPrompt = try container.decodeIfPresent(String.self,
                                                           forKey: .customSystemPrompt)
        inheritUserSettings = try container.decodeIfPresent(Bool.self,
                                                            forKey: .inheritUserSettings) ?? true
        workspacePath = try container.decodeIfPresent(String.self, forKey: .workspacePath)
        sessionLogPath = try container.decodeIfPresent(String.self, forKey: .sessionLogPath)
        machineAliases = try container.decodeIfPresent([String: String].self,
                                                       forKey: .machineAliases) ?? [:]
        defaultAgent = try container.decodeIfPresent(AgentKind.self, forKey: .defaultAgent) ?? .claude
        hermesBinaryPath = try container.decodeIfPresent(String.self, forKey: .hermesBinaryPath)
    }

    /// 自定义编码：环境变量只写排序后的键名（environmentKeys），
    /// 绝不写出 environment 对象或任何值（设计文档 §6.8）。
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(relayURL, forKey: .relayURL)
        try container.encode(machines, forKey: .machines)
        try container.encode(directMachines, forKey: .directMachines)
        try container.encodeIfPresent(claudeBinaryPath, forKey: .claudeBinaryPath)
        try container.encodeIfPresent(model, forKey: .model)
        try container.encodeIfPresent(effort, forKey: .effort)
        try container.encodeIfPresent(agent, forKey: .agent)
        try container.encode(permissionMode, forKey: .permissionMode)
        try container.encode(remoteToolsRequireApproval, forKey: .remoteToolsRequireApproval)
        try container.encode(environment.keys.sorted(), forKey: .environmentKeys)
        try container.encodeIfPresent(customSystemPrompt, forKey: .customSystemPrompt)
        try container.encode(inheritUserSettings, forKey: .inheritUserSettings)
        try container.encodeIfPresent(workspacePath, forKey: .workspacePath)
        try container.encodeIfPresent(sessionLogPath, forKey: .sessionLogPath)
        if !machineAliases.isEmpty {
            try container.encode(machineAliases, forKey: .machineAliases)
        }
        try container.encode(defaultAgent, forKey: .defaultAgent)
        try container.encodeIfPresent(hermesBinaryPath, forKey: .hermesBinaryPath)
    }
}
