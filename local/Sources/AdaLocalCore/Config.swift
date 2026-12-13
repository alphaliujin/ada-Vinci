import Foundation
import Darwin
import AdaProtocol

public struct ForwardConfig: Codable, Equatable, Sendable {
    public var listenPort: UInt16
    public var machine: String
    public var dialAddr: String
    public init(listenPort: UInt16, machine: String, dialAddr: String) {
        self.listenPort = listenPort
        self.machine = machine
        self.dialAddr = dialAddr
    }
}

public struct LocalFileConfig: Codable, Equatable, Sendable {
    public var relayURL: String
    public var clientToken: String
    public var machines: [String]
    public var forwards: [ForwardConfig]
    /// 已导入的被控端原始 token；旧配置缺失时默认为空。
    public var machineTokens: [String]
    public init(relayURL: String, clientToken: String, machines: [String],
                forwards: [ForwardConfig], machineTokens: [String] = []) {
        self.relayURL = relayURL
        self.clientToken = clientToken
        self.machines = machines
        self.forwards = forwards
        self.machineTokens = machineTokens
    }

    private enum CodingKeys: String, CodingKey {
        case relayURL, clientToken, machines, forwards, machineTokens
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        relayURL = try container.decode(String.self, forKey: .relayURL)
        clientToken = try container.decode(String.self, forKey: .clientToken)
        machines = try container.decode([String].self, forKey: .machines)
        forwards = try container.decode([ForwardConfig].self, forKey: .forwards)
        machineTokens = try container.decodeIfPresent([String].self, forKey: .machineTokens) ?? []
    }
}

public enum LocalConfigError: Error, Equatable {
    case missing(URL)
    case invalid(URL, String)

    public var message: String {
        switch self {
        case .missing(let url): return "配置文件不存在: \(url.path)"
        case .invalid(let url, let reason): return "配置无效（\(url.path)）: \(reason)"
        }
    }
}

public struct ForwardSpec {
    public static func parse(localPort: String, target: String) throws -> ForwardConfig {
        guard let lp = UInt16(localPort), lp > 0 else {
            throw LocalConfigError.invalid(URL(fileURLWithPath: localPort), "本地端口非法")
        }
        let parts = target.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, !parts[0].isEmpty, let rp = UInt16(parts[1]), rp > 0 else {
            throw LocalConfigError.invalid(URL(fileURLWithPath: target), "目标格式应为 machine:remotePort")
        }
        return ForwardConfig(listenPort: lp, machine: String(parts[0]), dialAddr: "127.0.0.1:\(rp)")
    }
}

public enum LocalConfigStore {
    public static func load(from url: URL = LocalPaths.configURL) throws -> LocalFileConfig {
        guard FileManager.default.fileExists(atPath: url.path) else { throw LocalConfigError.missing(url) }
        var st = stat()
        if stat(url.path, &st) != 0 { throw LocalConfigError.invalid(url, "无法读取文件") }
        if st.st_mode & 0o077 != 0 {
            throw LocalConfigError.invalid(url, "配置文件权限过宽，请执行 chmod 600")
        }
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch { throw LocalConfigError.invalid(url, "无法读取文件") }
        let cfg: LocalFileConfig
        do { cfg = try JSONDecoder().decode(LocalFileConfig.self, from: data) }
        catch { throw LocalConfigError.invalid(url, "JSON 解析失败") }
        try validate(cfg, url: url)
        return cfg
    }

    public static func save(_ config: LocalFileConfig, to url: URL = LocalPaths.configURL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(config)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func validate(_ cfg: LocalFileConfig, url: URL) throws {
        guard let parsed = URL(string: cfg.relayURL),
              parsed.host?.isEmpty == false,
              let scheme = parsed.scheme?.lowercased(),
              ["http", "https", "ws", "wss"].contains(scheme) else {
            throw LocalConfigError.invalid(url, "relayURL 无效")
        }
        guard RelayURLPolicy.permits(parsed) else {
            throw LocalConfigError.invalid(
                url, "relayURL 使用明文且主机非回环：请改用 https/wss，或设置 ADA_ALLOW_INSECURE=1")
        }
        guard !cfg.clientToken.isEmpty else { throw LocalConfigError.invalid(url, "clientToken 必填") }
        guard cfg.machineTokens.count <= MachineTokenScope.maxTokens else {
            throw LocalConfigError.invalid(
                url, "machineTokens 过多（最多 \(MachineTokenScope.maxTokens) 个）")
        }
        var seenHashes = Set<String>()
        for token in cfg.machineTokens {
            guard MachineTokenScope.isValidToken(token) else {
                throw LocalConfigError.invalid(
                    url, "machineTokens 含非法 token（应以 A- 开头且长度至少 16）")
            }
            guard seenHashes.insert(MachineTokenScope.hash(token)).inserted else {
                throw LocalConfigError.invalid(url, "machineTokens 含重复 token")
            }
        }
        var seenMachines = Set<String>()
        for machine in cfg.machines {
            guard !machine.isEmpty, seenMachines.insert(machine).inserted else {
                throw LocalConfigError.invalid(url, "machines 含空名或重复")
            }
        }
        var seenPorts = Set<UInt16>()
        for fwd in cfg.forwards {
            guard fwd.listenPort > 0 else { throw LocalConfigError.invalid(url, "转发端口非法") }
            guard !fwd.machine.isEmpty else { throw LocalConfigError.invalid(url, "转发 machine 为空") }
            guard HostPort.parse(fwd.dialAddr) != nil else {
                throw LocalConfigError.invalid(url, "dialAddr 无效: \(fwd.dialAddr)")
            }
            guard seenPorts.insert(fwd.listenPort).inserted else {
                throw LocalConfigError.invalid(url, "转发端口重复: \(fwd.listenPort)")
            }
        }
    }
}
