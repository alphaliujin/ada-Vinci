import Darwin
import Foundation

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
            .appendingPathComponent("AdaAgent", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    public static func load(from url: URL = defaultURL) throws -> AgentFileConfig {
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
        guard !cfg.token.isEmpty else { throw ConfigError.invalid(url, "token 必填") }
        guard !cfg.name.isEmpty else { throw ConfigError.invalid(url, "name 必填") }
        return cfg
    }
}
