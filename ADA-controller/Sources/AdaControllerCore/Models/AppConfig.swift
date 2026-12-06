// AppConfig.swift
// 非敏感配置的数据模型。
//
// 职责：描述 ADA-controller 的可持久化配置（relay 地址、被控机器清单、
// Claude 启动参数、权限模式、环境变量、工作目录等），并负责 JSON 编解码。
//
// 设计要点：
// - init(from:) 对每个字段使用 decodeIfPresent，字段缺失时回落到文档化
//   默认值，因此旧版本或手写的部分 JSON 可以直接加载；
// - 编码使用编译器合成的 Encodable 实现（全部字段都会写出）；
// - 纯值类型：无 I/O、无 UI；校验规则见 ConfigStore.validate(_:)。

import Foundation

/// 权限模式：对应 claude CLI 的 --permission-mode 语义。
public enum PermissionMode: String, Codable, Sendable, CaseIterable {
    /// 每次敏感工具调用都向用户确认（映射 CLI 的 manual）。
    case ask
    /// 自动接受文件编辑，其余敏感操作仍需确认。
    case acceptEdits
    /// 全部放行（映射 CLI 的 bypassPermissions），仅建议在受控环境使用。
    case bypass
}

/// ADA-controller 的非敏感配置。
public struct AppConfig: Codable, Equatable, Sendable {
    /// relayURL 的默认值（与设计文档及 AdaLocal 的历史默认一致）。
    public static let defaultRelayURL = "wss://relay.zaowu.team"

    /// relay 服务地址，默认 wss://relay.zaowu.team。
    public var relayURL: String
    /// 被控机器路由名清单，如 ["win-pc"]；去空白后不得为空或重复。
    public var machines: [String]
    /// claude 可执行文件路径；nil 表示按 BinaryLocator 的顺序自动发现。
    public var claudeBinaryPath: String?
    /// 模型名（sonnet/opus/haiku/fable 等）；nil 表示使用 CLI 默认。
    public var model: String?
    /// 思考强度：nil/low/medium/high/xhigh/max。
    public var effort: String?
    /// 权限模式，默认 .ask。
    public var permissionMode: PermissionMode
    /// 远程 MCP 工具是否逐次要求确认；默认 false（自动放行）。
    public var remoteToolsRequireApproval: Bool
    /// 传给 claude 的额外环境变量（键与值）。
    public var environment: [String: String]
    /// 追加到系统提示末尾的自定义内容。
    public var customSystemPrompt: String?
    /// 是否继承 ~/.claude 用户配置；默认 true（由 CLI 自行读取）。
    public var inheritUserSettings: Bool
    /// claude 会话工作目录；nil 表示使用 AppPaths.workspaceURL。
    public var workspacePath: String?

    /// 构造配置；所有参数都有默认值，调用方只需覆盖关心的字段。
    public init(relayURL: String = AppConfig.defaultRelayURL,
                machines: [String] = [],
                claudeBinaryPath: String? = nil,
                model: String? = nil,
                effort: String? = nil,
                permissionMode: PermissionMode = .ask,
                remoteToolsRequireApproval: Bool = false,
                environment: [String: String] = [:],
                customSystemPrompt: String? = nil,
                inheritUserSettings: Bool = true,
                workspacePath: String? = nil) {
        self.relayURL = relayURL
        self.machines = machines
        self.claudeBinaryPath = claudeBinaryPath
        self.model = model
        self.effort = effort
        self.permissionMode = permissionMode
        self.remoteToolsRequireApproval = remoteToolsRequireApproval
        self.environment = environment
        self.customSystemPrompt = customSystemPrompt
        self.inheritUserSettings = inheritUserSettings
        self.workspacePath = workspacePath
    }

    private enum CodingKeys: String, CodingKey {
        case relayURL, machines, claudeBinaryPath, model, effort, permissionMode
        case remoteToolsRequireApproval, environment, customSystemPrompt
        case inheritUserSettings, workspacePath
    }

    /// 自定义解码：字段缺失时使用文档化默认值，兼容部分/旧版 JSON。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        relayURL = try container.decodeIfPresent(String.self, forKey: .relayURL)
            ?? Self.defaultRelayURL
        machines = try container.decodeIfPresent([String].self, forKey: .machines) ?? []
        claudeBinaryPath = try container.decodeIfPresent(String.self, forKey: .claudeBinaryPath)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        effort = try container.decodeIfPresent(String.self, forKey: .effort)
        permissionMode = try container.decodeIfPresent(PermissionMode.self,
                                                       forKey: .permissionMode) ?? .ask
        remoteToolsRequireApproval = try container.decodeIfPresent(
            Bool.self, forKey: .remoteToolsRequireApproval) ?? false
        environment = try container.decodeIfPresent([String: String].self,
                                                    forKey: .environment) ?? [:]
        customSystemPrompt = try container.decodeIfPresent(String.self,
                                                           forKey: .customSystemPrompt)
        inheritUserSettings = try container.decodeIfPresent(Bool.self,
                                                            forKey: .inheritUserSettings) ?? true
        workspacePath = try container.decodeIfPresent(String.self, forKey: .workspacePath)
    }
}
