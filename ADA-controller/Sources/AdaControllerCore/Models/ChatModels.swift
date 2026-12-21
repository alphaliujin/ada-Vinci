// ChatModels.swift
// 会话消息模型：Claude 事件归约后的可持久化、可渲染形态。
//
// 这些类型是 ChatEventReducer 的产物，也是 ChatStore（持久化，Task 13）
// 与聊天界面（渲染，Task 14）的输入契约；字段名、顺序与初始化器签名已经固定，
// 下游任务直接依赖，不要随意改名。
//
// 设计取舍：
// - ChatMessage.Kind 用带关联值的 enum 表达「一条消息是什么」，渲染层按分支
//   直接 switch，避免字符串 subtype 与可选字段的组合爆炸；
// - Codable / Equatable 均由编译器合成：带关联值的 enum 会编码为
//   {"case名": {"关联值标签": 值, ...}} 的键值结构，往返无损，且新增分支时
//   旧数据解码会显式失败（而不是静默丢字段）；
// - 所有类型均为值语义且满足 Sendable，可在解码 actor 与 @MainActor UI 之间
//   安全传递；
// - 时间戳不在此处生成，由归约器以注入的 now 统一填写，测试可固定时间。

import Foundation

/// 会话使用的后台智能体。
public enum AgentKind: String, Codable, Sendable, CaseIterable {
    case claude
    case hermes

    /// 界面展示名称。
    public var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .hermes: return "Hermes"
        }
    }

    /// 结构化日志的来源标签。
    public var logSource: String { rawValue }
}

/// 一条聊天消息：稳定 id + 载荷（kind）+ 发生时间。
///
/// id 由归约器用默认值生成，写入磁盘后保持不变，SwiftUI 列表据此做增量更新；
/// kind 决定消息在界面上的呈现方式；timestamp 为事件被归约的时刻。
public struct ChatMessage: Identifiable, Codable, Equatable, Sendable {
    /// App 侧消息 id（非 CLI 的 tool_use id）。
    public var id: UUID
    /// 消息载荷，见 `Kind`。
    public var kind: Kind
    /// 消息产生时间（由归约器注入，保证同一事件内一致）。
    public var timestamp: Date

    /// 使用默认 UUID 构造；持久化读回时 id 来自解码。
    public init(id: UUID = UUID(), kind: Kind, timestamp: Date) {
        self.id = id
        self.kind = kind
        self.timestamp = timestamp
    }

    /// 消息载荷的全部分支。
    ///
    /// - user/assistant：用户输入与助手完整文本（Markdown 渲染）；
    /// - thinking：扩展思考块的完整文本；
    /// - toolUse：一次工具调用的 id、名称与紧凑排序 JSON 入参；
    /// - toolResult：工具执行结果，name 由归约器按 tool_use id 关联，
    ///   durationMs 预留给后续任务（当前归约为 nil）；
    /// - system：CLI 通知类文本（init、权限被拒等）；
    /// - result：一轮生成结束的摘要、成本与耗时。
    public enum Kind: Codable, Equatable, Sendable {
        case user(text: String)
        case assistant(text: String)
        case thinking(text: String)
        case toolUse(id: String, name: String, inputJSON: String)
        case toolResult(id: String, name: String, output: String, isError: Bool, durationMs: Int?)
        case system(text: String)
        case result(summary: String, costUSD: Double?, durationMs: Int?, isError: Bool)
    }
}

/// 会话级的最近一次 result 汇总：随 ChatSession 持久化，供界面显示成本与耗时。
///
/// 只保留「最近一次」，不累计多轮数据；nil 表示尚无成功/失败的 result 事件。
public struct UsageSummary: Codable, Equatable, Sendable {
    /// 最近一轮结果的总成本（美元）；CLI 未上报时为 nil。
    public var lastCostUSD: Double?
    /// 最近一轮结果的耗时（毫秒）；CLI 未上报时为 nil。
    public var lastDurationMs: Int?
    /// 最近一轮结果对应的 CLI 会话 id；用于后续 --resume。
    public var lastSessionID: String?

    /// 全部字段可选，缺省即为「尚无汇总」。
    public init(lastCostUSD: Double? = nil,
                lastDurationMs: Int? = nil,
                lastSessionID: String? = nil) {
        self.lastCostUSD = lastCostUSD
        self.lastDurationMs = lastDurationMs
        self.lastSessionID = lastSessionID
    }
}

/// 一次聊天会话的持久化形态（设计文档 §6.2）。
///
/// claudeSessionID 用于 CLI 的 --session-id / --resume；title 由首条用户输入
/// 或手动重命名确定；usage 为最近一次 result 的汇总（可选）。
///
/// boundMachines 是会话创建时选定的被控主机允许列表：空数组表示本机会话，
/// 不加载 ada MCP、不能操作远端主机；非空时 helper 只接受列表内的 machine。
/// 绑定在会话生命周期内固定，不随全局机器清单变化；旧版本转录没有该字段，
/// 解码时按空数组处理（升级后视为本机会话，fail closed）。
public struct ChatSession: Identifiable, Codable, Equatable, Sendable {
    /// App 侧会话 id。
    public var id: UUID
    /// CLI 会话 id；尚未从 system/init 或 result 获得时为 nil。
    public var claudeSessionID: String?
    /// 会话标题（列表展示用）。
    public var title: String
    /// 创建时间。
    public var createdAt: Date
    /// 最近更新时间（追加消息或收到 result 时刷新）。
    public var updatedAt: Date
    /// 全部消息，按追加顺序排列。
    public var messages: [ChatMessage]
    /// 最近一次 result 的成本/耗时汇总。
    public var usage: UsageSummary?
    /// 本会话允许操作的主机；空数组表示本机会话（不能操作远端主机）。
    public var boundMachines: [String]
    /// 直连绑定：机器名 → 稳定 UUID。仅包含 boundMachines 中的直连机器；
    /// 旧转录缺省为空，按 relay 名字处理（fail closed，不凭空获得直连身份）。
    public var directBindings: [String: UUID]
    /// 会话日志目录名（日志功能启用时写入；旧转录缺省 nil）。
    public var sessionLogDirectory: String?
    /// 会话使用的后台智能体；旧转录缺省视为 Claude。
    public var agentKind: AgentKind
    /// Hermes ACP 会话 id（用于 session/resume）；旧转录缺省 nil。
    public var hermesSessionID: String?

    /// 是否为不绑定任何被控主机的本机会话。
    public var isLocalSession: Bool { boundMachines.isEmpty }

    /// 逐字段构造；id 缺省自动生成，便于新建会话。
    public init(id: UUID = UUID(),
                claudeSessionID: String? = nil,
                title: String,
                createdAt: Date,
                updatedAt: Date,
                messages: [ChatMessage],
                usage: UsageSummary? = nil,
                boundMachines: [String] = [],
                directBindings: [String: UUID] = [:],
                sessionLogDirectory: String? = nil,
                agentKind: AgentKind = .claude,
                hermesSessionID: String? = nil) {
        self.id = id
        self.claudeSessionID = claudeSessionID
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.messages = messages
        self.usage = usage
        // 绑定列表在模型层即规范化：空白项/重复项不会影响“是否本机”的判断。
        self.boundMachines = MachineNames.normalized(boundMachines)
        self.directBindings = Self.normalizedBindings(directBindings)
        self.sessionLogDirectory = sessionLogDirectory
        self.agentKind = agentKind
        self.hermesSessionID = hermesSessionID
    }

    // MARK: - Codable

    private enum CodingKeys: String, CodingKey {
        case id
        case claudeSessionID
        case title
        case createdAt
        case updatedAt
        case messages
        case usage
        case boundMachines
        case directBindings
        case sessionLogDirectory
        case agentKind
        case hermesSessionID
    }

    /// 解码：boundMachines 使用 decodeIfPresent，保证旧转录（无该字段）
    /// 仍可加载，并按本机会话（空列表）处理；其余字段维持原有的必填语义。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        claudeSessionID = try container.decodeIfPresent(String.self, forKey: .claudeSessionID)
        title = try container.decode(String.self, forKey: .title)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        messages = try container.decode([ChatMessage].self, forKey: .messages)
        usage = try container.decodeIfPresent(UsageSummary.self, forKey: .usage)
        let decodedMachines = try container.decodeIfPresent([String].self, forKey: .boundMachines) ?? []
        boundMachines = MachineNames.normalized(decodedMachines)
        let decodedBindings = try container.decodeIfPresent([String: UUID].self,
                                                            forKey: .directBindings) ?? [:]
        directBindings = Self.normalizedBindings(decodedBindings)
        sessionLogDirectory = try container.decodeIfPresent(String.self,
                                                            forKey: .sessionLogDirectory)
        agentKind = try container.decodeIfPresent(AgentKind.self, forKey: .agentKind) ?? .claude
        hermesSessionID = try container.decodeIfPresent(String.self, forKey: .hermesSessionID)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(claudeSessionID, forKey: .claudeSessionID)
        try container.encode(title, forKey: .title)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encode(messages, forKey: .messages)
        try container.encodeIfPresent(usage, forKey: .usage)
        try container.encode(boundMachines, forKey: .boundMachines)
        try container.encode(directBindings, forKey: .directBindings)
        try container.encodeIfPresent(sessionLogDirectory, forKey: .sessionLogDirectory)
        try container.encode(agentKind, forKey: .agentKind)
        try container.encodeIfPresent(hermesSessionID, forKey: .hermesSessionID)
    }

    /// 绑定键去首尾空白；空键丢弃。UUID 是身份，不在此处按配置校验。
    private static func normalizedBindings(_ bindings: [String: UUID]) -> [String: UUID] {
        var result: [String: UUID] = [:]
        for (name, id) in bindings {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { result[trimmed] = id }
        }
        return result
    }
}

/// 一轮生成结束（ClaudeEvent.result）的结构化摘要。
///
/// 与 ChatMessage.Kind.result 的区别：本类型额外保留 sessionID，
/// 归约器用它更新会话的 claudeSessionID / usage（Task 13 消费）；
/// 属于瞬态派生值，不单独持久化；仍提供 Codable 合成以与其他模型保持
/// 一致的序列化能力（例如日志/快照导出），全部字段均可无损往返。
public struct ClaudeResultSummary: Codable, Equatable, Sendable {
    /// 摘要文本（CLI result 文本或 subtype 回退）。
    public var summary: String
    /// 本轮是否为错误结束。
    public var isError: Bool
    /// 本轮总成本（美元）；CLI 未上报时为 nil。
    public var costUSD: Double?
    /// 本轮耗时（毫秒）；CLI 未上报时为 nil。
    public var durationMs: Int?
    /// CLI 会话 id；用于 --resume。
    public var sessionID: String?

    /// 逐字段构造。
    public init(summary: String,
                isError: Bool,
                costUSD: Double?,
                durationMs: Int?,
                sessionID: String?) {
        self.summary = summary
        self.isError = isError
        self.costUSD = costUSD
        self.durationMs = durationMs
        self.sessionID = sessionID
    }
}
