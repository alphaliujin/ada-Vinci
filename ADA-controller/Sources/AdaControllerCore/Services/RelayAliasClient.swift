// RelayAliasClient.swift
// 控制端把机器别名同步到 relay 的 HTTP 客户端：
// PUT <http(s) 等价地址>/api/discovery/machines/<key>/alias，Bearer 控制端令牌。

import Foundation

public struct RelayAliasClient: Sendable {
    public typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public enum ClientError: Error, Equatable, LocalizedError {
        case invalidRelayURL
        case invalidResponse
        case httpStatus(Int)

        public var errorDescription: String? {
            switch self {
            case .invalidRelayURL: return "无法解析中继地址"
            case .invalidResponse: return "中继服务器响应无效"
            case .httpStatus(let code): return "中继服务器返回 HTTP \(code)"
            }
        }
    }

    private let fetch: Fetch

    public init(fetch: @escaping Fetch = { try await URLSession.shared.data(for: $0) }) {
        self.fetch = fetch
    }

    /// 推导别名接口地址：wss/https → https，ws/http → http；保留 base path；
    /// 机器标识作为单个路径段做百分号编码（标识含全角括号等字符）。
    public static func endpointURL(relayURL: URL, machineKey: String) throws -> URL {
        guard var components = URLComponents(url: relayURL, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased() else {
            throw ClientError.invalidRelayURL
        }
        switch scheme {
        case "https", "wss": components.scheme = "https"
        case "http", "ws": components.scheme = "http"
        default: throw ClientError.invalidRelayURL
        }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        let encodedKey = machineKey.addingPercentEncoding(withAllowedCharacters: allowed)
            ?? machineKey
        var basePath = components.percentEncodedPath
        if basePath.hasSuffix("/") { basePath.removeLast() }
        components.percentEncodedPath = basePath
            + "/api/discovery/machines/" + encodedKey + "/alias"
        guard let url = components.url else { throw ClientError.invalidRelayURL }
        return url
    }

    /// 设置或清除（alias 为 nil 或空串）机器别名。
    public func setAlias(relayURL: URL, token: String,
                         machineKey: String, alias: String?,
                         machineTokenHashes: [String] = []) async throws {
        let url = try Self.endpointURL(relayURL: relayURL, machineKey: machineKey)
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.timeoutInterval = 5
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !machineTokenHashes.isEmpty {
            request.setValue(machineTokenHashes.joined(separator: ","),
                             forHTTPHeaderField: "X-Ada-Machine-Token-Hashes")
        }
        let aliasValue = MachineAliases.normalized(alias) ?? ""
        request.httpBody = try JSONSerialization.data(withJSONObject: ["alias": aliasValue])
        let (_, response) = try await fetch(request)
        guard let http = response as? HTTPURLResponse else {
            throw ClientError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ClientError.httpStatus(http.statusCode)
        }
    }
}
