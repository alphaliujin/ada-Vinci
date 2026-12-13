import Darwin
import Foundation
import AdaProtocol

public struct AgentFileConfig: Codable, Equatable, Sendable {
    public var relayURL: String
    public var token: String
    public var name: String
    public init(relayURL: String, token: String, name: String) {
        self.relayURL = relayURL
        self.token = token
        self.name = name
    }
}

public enum ConfigError: Error, Equatable {
    case missing(URL)
    case invalid(URL, String)

    public var message: String {
        switch self {
        case .missing(let url):
            return "配置文件不存在: \(url.path)"
        case .invalid(let url, let reason):
            return "配置无效（\(url.path)）: \(reason)"
        }
    }
}

public struct ConfigLoader {
    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("agent-mac", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    /// 旧应用（AdaAgent.app）使用的配置路径；首次启动时复制到 defaultURL。
    public static var legacyURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AdaAgent", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    public static func load(from url: URL = defaultURL,
                            legacyURL: URL? = nil) throws -> AgentFileConfig {
        // 迁移只对默认路径生效：自定义 from:（测试/工具）不得读取真实用户目录。
        let legacy = legacyURL ?? (url == defaultURL ? ConfigLoader.legacyURL : nil)
        if !FileManager.default.fileExists(atPath: url.path),
           let legacy,
           FileManager.default.fileExists(atPath: legacy.path) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: legacy, to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                  ofItemAtPath: url.path)
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ConfigError.missing(url)
        }
        var fileStat = stat()
        guard stat(url.path, &fileStat) == 0 else {
            throw ConfigError.invalid(url, "无法读取文件")
        }
        guard fileStat.st_mode & 0o077 == 0 else {
            throw ConfigError.invalid(url, "配置文件权限过宽，请执行 chmod 600")
        }
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch { throw ConfigError.invalid(url, "无法读取文件") }
        let cfg: AgentFileConfig
        do { cfg = try JSONDecoder().decode(AgentFileConfig.self, from: data) }
        catch { throw ConfigError.invalid(url, "JSON 解析失败") }
        guard let parsed = URL(string: cfg.relayURL),
              parsed.host?.isEmpty == false,
              let scheme = parsed.scheme?.lowercased(),
              ["http", "https", "ws", "wss"].contains(scheme) else {
            throw ConfigError.invalid(url, "relayURL 无效")
        }
        guard RelayURLPolicy.permits(parsed) else {
            throw ConfigError.invalid(
                url, "relayURL 使用明文且主机非回环：请改用 https/wss，或设置 ADA_ALLOW_INSECURE=1")
        }
        guard !cfg.token.isEmpty else { throw ConfigError.invalid(url, "token 必填") }
        guard !cfg.name.isEmpty else { throw ConfigError.invalid(url, "name 必填") }
        return cfg
    }
}
