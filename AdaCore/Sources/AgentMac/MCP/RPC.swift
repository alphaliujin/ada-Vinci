import Foundation

public struct RPCError: Error, Equatable {
    public let code: Int
    public let message: String
    public init(code: Int, message: String) {
        self.code = code
        self.message = message
    }
}

public struct RPCRequest {
    public let id: Any?
    public let method: String
    public let params: [String: Any]?
    public var isNotification: Bool { id == nil }
    public var idKey: String { "\(id ?? "null")" }
    public init(id: Any?, method: String, params: [String: Any]?) {
        self.id = id
        self.method = method
        self.params = params
    }
}
