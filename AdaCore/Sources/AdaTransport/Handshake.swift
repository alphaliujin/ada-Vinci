import Foundation
import SystemConfiguration
import AdaProtocol

public enum HandshakeError: Error, Equatable {
    case unauthorized(Int)
    case versionMismatch
    case machineMismatch
    case registerTimeout
    case closed
    case protocolError(String)
}

public enum Handshake {
    public typealias Dialer = @Sendable (URL, [String: String]) async throws -> Transport
    public typealias StatusProbe = @Sendable (URL, [String: String]) async -> Int?

    /// 默认拨号器：建立 WebSocket 传输。Agent 包装它做流量统计时复用同一实现。
    public static let defaultDialer: Dialer = { url, headers in
        WSTransport(url: url, headers: headers)
    }

    /// register 用的主机名：优先稳定的 Bonjour 本地主机名。
    /// ProcessInfo.hostName 在 macOS 上可能随 DNS 解析状态在 "mac" 与 "xxx.local" 间漂移，
    /// 会让客户端展示标识（公网IP-主机名-私网IP）不稳定。
    static func registerHostname() -> String {
        var local: String?
        if let cf = SCDynamicStoreCopyLocalHostName(nil) {
            local = cf as String
        }
        return preferredHostname(local: local, fallback: ProcessInfo.processInfo.hostName)
    }

    static func preferredHostname(local: String?, fallback: String) -> String {
        let trimmed = local?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? fallback : trimmed
    }

    public static func connectAndRegister(
        baseURL: URL, endpoint: String, token: String, role: String,
        machineName: String, handler: Session.Handler?,
        dialer: Dialer? = nil, statusProbe: StatusProbe? = nil,
        privateIP: String? = nil, clientType: String? = nil,
        machineTokenHashes: [String]? = nil,
        timeout: Duration = .seconds(10)
    ) async throws -> (Session, RegisteredEvent) {
        let url = try endpointURL(baseURL, endpoint)
        // URLSession.data(for:) 只支持 http/https：探测必须用 http(s) 等价 URL，
        // 否则对 wss 端点永远拿不到 401/403，无效 token 会被当成可重试的普通错误。
        let probeURL = httpProbeURL(for: url) ?? url
        let headers = ["Authorization": "Bearer \(token)"]
        let transport: Transport
        do {
            transport = try await (dialer ?? Handshake.defaultDialer)(url, headers)
        } catch {
            let status = await (statusProbe ?? WSTransport.probeHTTPStatus)(probeURL, headers)
            if status == 401 || status == 403 { throw HandshakeError.unauthorized(status!) }
            throw error
        }
        // §6.1：agent 连接上只有 relay 发起 OPEN（本端接受）；client 连接上只有 client 发起 OPEN。
        let sessionRole: Session.Role = (role == "agent") ? .acceptor : .initiator
        let session = Session(transport: transport, role: sessionRole, handler: handler)
        var reg = RegisterEvent(role: role, machineName: machineName)
        reg.hostname = registerHostname()
        reg.privateIP = privateIP
        reg.clientType = clientType
        if role == "client" {
            reg.machineTokenHashes = machineTokenHashes
        }
        if role == "agent" {
            reg.os = "macos"
            reg.arch = currentArch()
            reg.agentVersion = AgentVersion.value
        }
        do {
            do {
                try await session.sendEvent(try JSONEncoder().encode(reg))
            } catch {
                // WSTransport.init 立即返回，升级被拒（401/403）会从 send 而非 dial 暴露；
                // 探测一次状态码，避免把无效 token 当成可重试的普通网络错误。
                let status = await (statusProbe ?? WSTransport.probeHTTPStatus)(probeURL, headers)
                if status == 401 || status == 403 { throw HandshakeError.unauthorized(status!) }
                throw error
            }

            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                switch await session.nextEvent(timeout: deadline - ContinuousClock.now) {
                case .event(let data):
                    let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    switch object?["type"] as? String {
                    case "registered":
                        return (session, try JSONDecoder().decode(RegisteredEvent.self, from: data))
                    case "error":
                        let ev = try JSONDecoder().decode(ErrorEvent.self, from: data)
                        await session.close()
                        switch ev.code {
                        case "VERSION_MISMATCH": throw HandshakeError.versionMismatch
                        case "MACHINE_MISMATCH": throw HandshakeError.machineMismatch
                        default: throw HandshakeError.protocolError(ev.code)
                        }
                    default: continue
                    }
                case .timeout:
                    await session.close()
                    throw HandshakeError.registerTimeout
                case .closed:
                    await session.close()
                    let status = await (statusProbe ?? WSTransport.probeHTTPStatus)(probeURL, headers)
                    if status == 401 || status == 403 { throw HandshakeError.unauthorized(status!) }
                    throw HandshakeError.closed
                }
            }
            await session.close()
            throw HandshakeError.registerTimeout
        } catch {
            // 任何注册阶段的失败（含 registered/error 负载解码失败）都必须关闭会话，
            // 否则读循环与传输会泄漏。close() 幂等，上面的显式关闭不会重复生效。
            await session.close()
            throw error
        }
    }

    /// 构造 WebSocket endpoint URL：scheme 大小写不敏感，
    /// https/wss → wss（TLS），http/ws → ws；其余 scheme 一律拒绝，
    /// 绝不静默降级为明文（Bearer token 会被泄露）。非回环的明文地址
    /// 默认拒绝，需 ADA_ALLOW_INSECURE=1 显式放行。
    public static func endpointURL(
        _ base: URL, _ endpoint: String,
        allowInsecure: Bool = RelayURLPolicy.allowsInsecureTransport
    ) throws -> URL {
        guard let components = URLComponents(url: base, resolvingAgainstBaseURL: false),
              let rawScheme = components.scheme else {
            throw HandshakeError.protocolError("无法解析 relay URL")
        }
        let wsScheme: String
        switch rawScheme.lowercased() {
        case "https", "wss": wsScheme = "wss"
        case "http", "ws":
            guard RelayURLPolicy.permits(base, allowInsecure: allowInsecure) else {
                throw HandshakeError.protocolError(
                    "明文 relay 地址 \(base.absoluteString) 的主机非回环：请改用 https/wss，或设置 ADA_ALLOW_INSECURE=1")
            }
            wsScheme = "ws"
        default: throw HandshakeError.protocolError("不支持的 relay scheme: \(rawScheme)")
        }
        var out = components
        out.scheme = wsScheme
        var path = out.path
        if path.hasSuffix("/") { path.removeLast() }
        out.path = path + "/" + endpoint
        guard let url = out.url else {
            throw HandshakeError.protocolError("无法构造 relay endpoint URL")
        }
        return url
    }

    /// endpoint URL 的 http(s) 等价形式（路径不变），供状态探测使用。
    static func httpProbeURL(for endpoint: URL) -> URL? {
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { return nil }
        switch endpoint.scheme?.lowercased() {
        case "wss", "https": components.scheme = "https"
        case "ws", "http": components.scheme = "http"
        default: return nil
        }
        return components.url
    }
}

func currentArch() -> String {
    #if arch(arm64)
    return "arm64"
    #else
    return "x86_64"
    #endif
}
