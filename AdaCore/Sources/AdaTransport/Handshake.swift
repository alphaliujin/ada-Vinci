import Foundation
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

    public static func connectAndRegister(
        baseURL: URL, endpoint: String, token: String, role: String,
        machineName: String, handler: Session.Handler?,
        dialer: Dialer? = nil, statusProbe: StatusProbe? = nil,
        timeout: Duration = .seconds(10)
    ) async throws -> (Session, RegisteredEvent) {
        let url = endpointURL(baseURL, endpoint)
        let headers = ["Authorization": "Bearer \(token)"]
        let transport: Transport
        do {
            transport = try await (dialer ?? { url, headers in
                WSTransport(url: url, headers: headers)
            })(url, headers)
        } catch {
            let status = await (statusProbe ?? WSTransport.probeHTTPStatus)(url, headers)
            if status == 401 || status == 403 { throw HandshakeError.unauthorized(status!) }
            throw error
        }
        // §6.1：agent 连接上只有 relay 发起 OPEN（本端接受）；client 连接上只有 client 发起 OPEN。
        let sessionRole: Session.Role = (role == "agent") ? .acceptor : .initiator
        let session = Session(transport: transport, role: sessionRole, handler: handler)
        var reg = RegisterEvent(role: role, machineName: machineName)
        reg.hostname = ProcessInfo.processInfo.hostName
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
                let status = await (statusProbe ?? WSTransport.probeHTTPStatus)(url, headers)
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
                    let status = await (statusProbe ?? WSTransport.probeHTTPStatus)(url, headers)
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

    public static func endpointURL(_ base: URL, _ endpoint: String) -> URL {
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        components.scheme = (components.scheme == "https") ? "wss" : "ws"
        var path = components.path
        if path.hasSuffix("/") { path.removeLast() }
        components.path = path + "/" + endpoint
        return components.url!
    }
}

func currentArch() -> String {
    #if arch(arm64)
    return "arm64"
    #else
    return "x86_64"
    #endif
}
