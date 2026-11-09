import Foundation
import AdaProtocol

public struct Tool {
    public let name: String
    public let description: String
    public let schemaJSON: String
    public let run: (Data, ToolContext) async throws -> [String: Any]

    public init(name: String, description: String, schemaJSON: String,
                run: @escaping (Data, ToolContext) async throws -> [String: Any]) {
        self.name = name
        self.description = description
        self.schemaJSON = schemaJSON
        self.run = run
    }
}

public final class ToolContext: @unchecked Sendable {
    public let channel: Channel
    public let notifications: NDJSONWriter
    public init(channel: Channel, notifications: NDJSONWriter) {
        self.channel = channel
        self.notifications = notifications
    }
}

public struct ToolRegistry {
    private var tools: [String: Tool] = [:]
    private var order: [String] = []

    public init() {}

    public mutating func register(_ tool: Tool) {
        if tools[tool.name] == nil { order.append(tool.name) }
        tools[tool.name] = tool
    }

    public func tool(named name: String) -> Tool? { tools[name] }
    public var list: [Tool] { order.compactMap { tools[$0] } }
    public var names: [String] { order }
}

extension ToolRegistry {
    public static func `default`(exec: ExecOptions) -> ToolRegistry {
        var registry = ToolRegistry()
        registerExecTools(&registry, options: exec)
        registerFileTools(&registry)
        registerSystemTools(&registry)
        return registry
    }
}
