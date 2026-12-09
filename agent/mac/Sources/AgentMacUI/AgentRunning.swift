import Foundation
import AgentMac

/// 视图模型依赖的 agent 能力。生产实现是 AgentMac.Agent；测试注入可控替身，
/// 以便验证重载时「先停旧、再起新」的顺序与单飞语义。
public protocol AgentRunning: Sendable {
    func run() async throws
    func stop() async
    func status() async -> AgentStatus
    var logs: LogQueue { get }
}

extension Agent: AgentRunning {}
