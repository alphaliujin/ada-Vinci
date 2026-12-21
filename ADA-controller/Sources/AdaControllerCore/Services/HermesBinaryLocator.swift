// HermesBinaryLocator.swift
// hermes-acp 可执行文件的发现与版本解析（对齐 ClaudeBinaryLocator 的约定）。
//
// 发现顺序：显式路径 → 注入候选链（测试）→ PATH 各目录 → 常见安装位置
// （包含 Hermes Agent.app 内置 payload）→ /bin/zsh -lc 'command -v hermes-acp'。

import Foundation

/// hermes-acp 可执行文件定位器。
public struct HermesBinaryLocator: Sendable {

    /// 注入的候选链；nil 表示使用默认链。
    private let candidates: [URL]?
    /// 注入的版本探测实现；nil 表示真实运行 `--version`。
    private let versionProbe: (@Sendable (URL) async -> String?)?

    public init(candidates: [URL]? = nil,
                versionProbe: (@Sendable (URL) async -> String?)? = nil) {
        self.candidates = candidates
        self.versionProbe = versionProbe
    }

    /// 按约定顺序寻找可用的 hermes-acp 可执行文件。
    public func locate(explicitPath: String?) async -> URL? {
        if let rawPath = explicitPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawPath.isEmpty {
            let url = URL(fileURLWithPath: rawPath)
            if isExecutable(url) {
                return url
            }
        }
        if let candidates {
            return candidates.first(where: isExecutable)
        }
        for url in Self.defaultCandidates() where isExecutable(url) {
            return url
        }
        return await shellCandidate()
    }

    /// 探测版本：trim 后首个空白分隔 token；失败/非零退出返回 nil。
    public func version(at url: URL) async -> String? {
        if let versionProbe {
            return await versionProbe(url)
        }
        do {
            let result = try await ProcessRunner().run(executable: url,
                                                       arguments: ["--version"],
                                                       timeout: 5)
            let output = String(decoding: result.stdout, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return output.split(whereSeparator: { $0.isWhitespace })
                .first
                .map(String.init)
        } catch {
            return nil
        }
    }

    // MARK: - 私有实现

    private func isExecutable(_ url: URL) -> Bool {
        let path = url.path
        guard !path.isEmpty else { return false }
        let manager = FileManager.default
        return manager.fileExists(atPath: path) && manager.isExecutableFile(atPath: path)
    }

    private static func defaultCandidates() -> [URL] {
        var urls: [URL] = []
        let pathValue = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for directory in pathValue.split(separator: ":") where !directory.isEmpty {
            urls.append(URL(fileURLWithPath: String(directory))
                .appendingPathComponent("hermes-acp"))
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        urls.append(home.appendingPathComponent(".local/bin/hermes-acp"))
        urls.append(URL(fileURLWithPath:
            "/Applications/Hermes Agent.app/Contents/Resources/agent-payload/bin/hermes-acp"))
        urls.append(URL(fileURLWithPath: "/opt/homebrew/bin/hermes-acp"))
        urls.append(URL(fileURLWithPath: "/usr/local/bin/hermes-acp"))
        return urls
    }

    private func shellCandidate() async -> URL? {
        do {
            let result = try await ProcessRunner().run(
                executable: URL(fileURLWithPath: "/bin/zsh"),
                arguments: ["-lc", "command -v hermes-acp"],
                timeout: 5
            )
            let path = String(decoding: result.stdout, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { return nil }
            let url = URL(fileURLWithPath: path)
            return isExecutable(url) ? url : nil
        } catch {
            return nil
        }
    }
}
