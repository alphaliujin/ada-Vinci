import Foundation

public let protoVersion = 1
public enum AgentVersion { public static var value = "V0.9.0.1" }
public enum AgentName { public static let value = "agent-mac" }

public struct RegisterEvent: Codable, Sendable {
    public var type = "register"
    public var protoVersion = 1
    public var role: String
    public var machineName: String?
    public var hostname: String?
    public var os: String?
    public var arch: String?
    public var agentVersion: String?
    public var privateIP: String?

    public init(role: String, machineName: String) {
        self.role = role
        self.machineName = machineName.isEmpty ? nil : machineName
    }
}

public struct RegisteredEvent: Codable, Sendable {
    public var type: String
    public var protoVersion: Int
    public var machineName: String?
    public var attached: Bool
}

public struct AttachEvent: Codable, Sendable {
    public var type: String
    public var client: String
    public var channels: Int
}

public struct DetachEvent: Codable, Sendable {
    public var type: String
    public var client: String
}

public struct ErrorEvent: Codable, Sendable {
    public var type: String
    public var code: String
    public var supported: [Int]?
}
