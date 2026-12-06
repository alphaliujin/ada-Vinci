// ClaudeBinaryLocator.swift
// claude CLI 可执行文件的发现与版本校验（设计文档 §6.4）。
//
// 发现顺序（全部失败才返回 nil）：
// 1. 设置中的显式路径（必须存在且可执行）；
// 2. 若注入了 candidates（测试/特殊部署）则只用该候选链；否则使用默认链：
//    a. PATH 中各目录下的 claude（GUI 进程的 PATH 通常不含用户目录，仍保留）；
//    b. 常见安装位置：~/.local/bin/claude、/opt/homebrew/bin/claude、
//       /usr/local/bin/claude、~/.claude/local/claude；
//    c. /bin/zsh -lc 'command -v claude'（登录 shell 能看到用户自定义 PATH，
//       经 ProcessRunner 执行，5 秒超时，失败静默）。
//
// 可用性校验：version(at:) 运行 `claude --version`（经 ProcessRunner，5 秒超时），
// 取 trim 后第一个空白分隔 token（例如 "2.1.296 (Claude Code)" → "2.1.296"）。
//
// 约定：所有进程调用都在 do/catch 中，失败返回 nil；本类型没有任何可崩溃分支
// （无 try! / as!）。版本结果是否缓存由调用方决定（本类型保持无状态、可测）。

import Foundation

/// claude 可执行文件定位器。
public struct ClaudeBinaryLocator: Sendable {

    /// 注入的候选链；nil 表示使用默认链（PATH → 常见路径 → 登录 shell）。
    /// 非 nil 时（包括空数组）完全取代默认链，测试因此不会触碰真实安装。
    private let candidates: [URL]?
    /// 注入的版本探测实现；nil 表示真实运行 `--version`。
    private let versionProbe: (@Sendable (URL) async -> String?)?

    /// 创建定位器。
    ///
    /// - Parameters:
    ///   - candidates: 候选可执行文件链；nil 使用默认链。
    ///   - versionProbe: 版本探测桩；nil 时通过 ProcessRunner 运行 `--version`。
    public init(candidates: [URL]? = nil,
                versionProbe: (@Sendable (URL) async -> String?)? = nil) {
        self.candidates = candidates
        self.versionProbe = versionProbe
    }

    /// 按 §6.4 的顺序寻找可用的 claude 可执行文件。
    ///
    /// - Parameter explicitPath: 设置中的显式路径；空白或不可执行时继续查找。
    /// - Returns: 第一个「存在且可执行」的文件 URL；找不到返回 nil。
    public func locate(explicitPath: String?) async -> URL? {
        // 1. 显式路径优先：存在 + 可执行才算命中，否则静默回退。
        if let rawPath = explicitPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawPath.isEmpty {
            let url = URL(fileURLWithPath: rawPath)
            if isExecutable(url) {
                return url
            }
        }

        // 2. 注入候选链（测试/特殊部署）完全取代默认链。
        if let candidates {
            return candidates.first(where: isExecutable)
        }

        // 3. 默认链：PATH → 常见路径 → 登录 shell 查询。
        for url in Self.defaultCandidates() where isExecutable(url) {
            return url
        }
        return await shellCandidate()
    }

    /// 探测 claude 版本：trim 后首个空白分隔 token；失败/非零退出返回 nil。
    ///
    /// - Parameter url: 可执行文件 URL。
    /// - Returns: 例如 "2.1.296"；无法获取时为 nil。
    public func version(at url: URL) async -> String? {
        // 注入桩优先（测试不真正启动进程）。
        if let versionProbe {
            return await versionProbe(url)
        }
        do {
            let result = try await ProcessRunner().run(executable: url,
                                                       arguments: ["--version"],
                                                       timeout: 5)
            let output = String(decoding: result.stdout, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // 首个空白分隔 token 即版本号（"2.1.296 (Claude Code)" → "2.1.296"）。
            return output.split(whereSeparator: { $0.isWhitespace })
                .first
                .map(String.init)
        } catch {
            return nil
        }
    }

    // MARK: - 私有实现

    /// 判断路径是否为「存在且可执行」的普通文件。
    /// isExecutableFile 本身也包含存在性检查，这里显式再查一次以便语义清晰。
    private func isExecutable(_ url: URL) -> Bool {
        let path = url.path
        guard !path.isEmpty else { return false }
        let manager = FileManager.default
        return manager.fileExists(atPath: path) && manager.isExecutableFile(atPath: path)
    }

    /// 默认候选链（不含登录 shell 查询）：PATH 目录在前，常见安装位置在后。
    private static func defaultCandidates() -> [URL] {
        var urls: [URL] = []
        // PATH 中的各目录（跳过空项，例如结尾冒号产生的空片段）。
        let pathValue = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for directory in pathValue.split(separator: ":") where !directory.isEmpty {
            urls.append(URL(fileURLWithPath: String(directory))
                .appendingPathComponent("claude"))
        }
        // 常见安装位置（Homebrew、npm 全局、官方本地安装等）。
        let home = FileManager.default.homeDirectoryForCurrentUser
        urls.append(home.appendingPathComponent(".local/bin/claude"))
        urls.append(URL(fileURLWithPath: "/opt/homebrew/bin/claude"))
        urls.append(URL(fileURLWithPath: "/usr/local/bin/claude"))
        urls.append(home.appendingPathComponent(".claude/local/claude"))
        return urls
    }

    /// 通过登录 shell 查询 claude：`/bin/zsh -lc 'command -v claude'`。
    /// 失败（非零退出、超时、输出为空或不可执行）静默返回 nil。
    private func shellCandidate() async -> URL? {
        do {
            let result = try await ProcessRunner().run(
                executable: URL(fileURLWithPath: "/bin/zsh"),
                arguments: ["-lc", "command -v claude"],
                timeout: 5
            )
            let path = String(decoding: result.stdout, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { return nil }
            let url = URL(fileURLWithPath: path)
            // command -v 可能输出别名等非路径文本；仍要求可执行文件。
            return isExecutable(url) ? url : nil
        } catch {
            return nil
        }
    }
}
