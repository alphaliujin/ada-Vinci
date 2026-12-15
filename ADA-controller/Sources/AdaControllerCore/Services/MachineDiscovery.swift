// MachineDiscovery.swift
// relay 被控机发现客户端：GET <base path>/api/discovery/machines，
// 用控制端令牌鉴权，解析在线 agent 的精简清单。协议 v1 不变。

import Foundation
import AdaProtocol

/// 一台由 relay 报告在线的被控机。
public struct DiscoveredMachine: Sendable, Equatable {
    /// 分组名（agent 配置的 name），不要求唯一。
    public var name: String
    /// relay 注册表唯一键：主机名（私网IP）；旧版 relay 不返回。
    public var key: String
    public var identity: String
    public var os: String
    public var arch: String
    public var agentVersion: String
    public var connectedForSec: Int
    /// relay 侧保存的机器别名；空串表示无别名。
    public var alias: String

    public init(name: String, identity: String, os: String, arch: String,
                agentVersion: String, connectedForSec: Int, key: String = "",
                alias: String = "") {
        self.name = name
        self.key = key
        self.identity = identity
        self.os = os
        self.arch = arch
        self.agentVersion = agentVersion
        self.connectedForSec = connectedForSec
        self.alias = alias
    }

    /// 路由/去重键：新版 relay 用 key（机器身份），旧版退回分组名。
    public var routeName: String { key.isEmpty ? name : key }

    /// 展示名：别名优先，其次机器身份，最后退回路由键。
    public var label: String {
        if !alias.isEmpty { return alias }
        return identity.isEmpty ? routeName : identity
    }
}

/// 发现实现的注入点（监控服务与测试共用）。
public protocol MachineDiscovering: Sendable {
    func discoverMachines() async throws -> [DiscoveredMachine]
}

public enum MachineDiscoveryError: Error, Equatable, Sendable, LocalizedError {
    case invalidURL
    case httpStatus(Int)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "无法解析 relay 地址"
        case .httpStatus(let code):
            return "发现接口返回 HTTP \(code)"
        case .invalidResponse:
            return "发现接口响应格式无效"
        }
    }
}

public struct RelayMachineDiscovery: MachineDiscovering {
    public typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private let relayURL: URL
    private let token: String
    private let machineTokenHashes: [String]
    private let fetch: Fetch

    public init(relayURL: URL, token: String,
                machineTokenHashes: [String] = [],
                fetch: @escaping Fetch = { try await URLSession.shared.data(for: $0) }) {
        self.relayURL = relayURL
        self.token = token
        self.machineTokenHashes = machineTokenHashes
        self.fetch = fetch
    }

    /// 由 relay 地址推导发现接口 URL：wss/https → https，ws/http → http；
    /// 路径语义与 Handshake.endpointURL 一致（保留 base path）。
    static func discoveryURL(_ relayURL: URL) throws -> URL {
        guard var components = URLComponents(url: relayURL, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased() else {
            throw MachineDiscoveryError.invalidURL
        }
        switch scheme {
        case "https", "wss":
            components.scheme = "https"
        case "http", "ws":
            components.scheme = "http"
        default:
            throw MachineDiscoveryError.invalidURL
        }
        var path = components.path
        if path.hasSuffix("/") { path.removeLast() }
        components.path = path + "/api/discovery/machines"
        guard let url = components.url else {
            throw MachineDiscoveryError.invalidURL
        }
        return url
    }

    public func discoverMachines() async throws -> [DiscoveredMachine] {
        let url = try Self.discoveryURL(relayURL)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        // 发现运行在监控循环内：必须有界超时，避免 HTTPS 面挂起时拖住探活/发布快照。
        request.timeoutInterval = 5
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if !machineTokenHashes.isEmpty {
            request.setValue(machineTokenHashes.joined(separator: ","),
                             forHTTPHeaderField: MachineTokenScope.headerName)
        }

        let (data, response) = try await fetch(request)
        guard let http = response as? HTTPURLResponse else {
            throw MachineDiscoveryError.invalidResponse
        }
        guard http.statusCode == 200 else {
            throw MachineDiscoveryError.httpStatus(http.statusCode)
        }
        let payload: Payload
        do {
            payload = try JSONDecoder().decode(Payload.self, from: data)
        } catch {
            throw MachineDiscoveryError.invalidResponse
        }
        return payload.machines
            .map { $0.machine }
            .filter { !$0.routeName.isEmpty }
    }

    private struct Payload: Decodable {
        let machines: [Item]
    }

    private struct Item: Decodable {
        let key: String?
        let name: String?
        let identity: String?
        let alias: String?
        let os: String?
        let arch: String?
        let agentVersion: String?
        let connectedForSec: Int?

        var machine: DiscoveredMachine {
            DiscoveredMachine(name: name ?? "", identity: identity ?? "",
                              os: os ?? "", arch: arch ?? "",
                              agentVersion: agentVersion ?? "",
                              connectedForSec: connectedForSec ?? 0,
                              key: key ?? "",
                              alias: alias ?? "")
        }
    }
}
