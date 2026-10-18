import Foundation

public enum RelayState: String, Sendable {
    case connecting, connected, reconnecting, stopped
}

public struct AgentStatus: Sendable, Equatable {
    public var state: RelayState
    public var attachedCount: Int
    public var lastError: String?
    public init(state: RelayState, attachedCount: Int = 0, lastError: String? = nil) {
        self.state = state
        self.attachedCount = attachedCount
        self.lastError = lastError
    }
}
