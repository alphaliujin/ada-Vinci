import Foundation

public enum RelayState: String, Sendable {
    case connecting, connected, reconnecting, stopped
}

public struct AgentStatus: Sendable, Equatable {
    public var state: RelayState
    public var attachedCount: Int
    public var lastError: String?
    public var bytesIn: Int64
    public var bytesOut: Int64

    public init(state: RelayState, attachedCount: Int = 0, lastError: String? = nil,
                bytesIn: Int64 = 0, bytesOut: Int64 = 0) {
        self.state = state
        self.attachedCount = attachedCount
        self.lastError = lastError
        self.bytesIn = bytesIn
        self.bytesOut = bytesOut
    }
}
