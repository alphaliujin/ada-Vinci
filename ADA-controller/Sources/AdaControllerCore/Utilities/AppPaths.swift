// AppPaths.swift
// 应用数据目录的单一事实来源。
//
// 职责：集中计算 ADA-controller 的 support 根目录及其下的 config.json、
// sessions/、workspace/、mcp/ 路径，并提供 ensureDirectories() 创建目录
// （权限统一 0700）。所有路径按需计算、不做缓存。
//
// 约定：环境变量 ADA_CONTROLLER_SUPPORT 可在每次访问时覆盖 support 根目录
// （测试与手动运行使用）；未设置时使用
// ~/Library/Application Support/ADA-controller。

import Darwin
import Foundation

/// ADA-controller 的文件系统路径集合。
public enum AppPaths {
    /// 覆盖 support 根目录的环境变量名。
    public static let supportOverrideEnvironmentKey = "ADA_CONTROLLER_SUPPORT"

    /// support 根目录：$ADA_CONTROLLER_SUPPORT，或
    /// ~/Library/Application Support/ADA-controller。
    public static var supportDirectory: URL {
        // 每次访问都重新读取环境变量，保证测试可在同一进程内切换目录。
        if let override = getenv(supportOverrideEnvironmentKey)
            .flatMap({ String(validatingUTF8: $0) }),
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ADA-controller",
                                    isDirectory: true)
    }

    /// 非敏感配置文件 config.json（目录 0700、文件 0600）。
    public static var configURL: URL {
        supportDirectory.appendingPathComponent("config.json", isDirectory: false)
    }

    /// 会话转录目录：sessions/<uuid>.json（文件 0600）。
    public static var sessionsDirectory: URL {
        supportDirectory.appendingPathComponent("sessions", isDirectory: true)
    }

    /// claude 会话的默认工作目录（可被配置项 workspacePath 覆盖）。
    public static var workspaceURL: URL {
        supportDirectory.appendingPathComponent("workspace", isDirectory: true)
    }

    /// 每会话 MCP 配置文件目录（helper 配置，文件 0600）。
    public static var mcpDirectory: URL {
        supportDirectory.appendingPathComponent("mcp", isDirectory: true)
    }

    /// 直连 SSH 的私有目录：askpass FIFO 与应用自有的 known_hosts（0700）。
    public static var sshDirectory: URL {
        supportDirectory.appendingPathComponent("ssh", isDirectory: true)
    }

    /// 应用自有的 known_hosts；不读写用户的 ~/.ssh/known_hosts。
    public static var sshKnownHostsURL: URL {
        sshDirectory.appendingPathComponent("known_hosts", isDirectory: false)
    }

    /// 创建 support/sessions/workspace/mcp/ssh 目录，权限统一收紧为 0700。
    public static func ensureDirectories() throws {
        try ensureDirectory(supportDirectory)
        try ensureDirectory(sessionsDirectory)
        try ensureDirectory(workspaceURL)
        try ensureDirectory(mcpDirectory)
        try ensureDirectory(sshDirectory)
    }

    /// 创建目录（含中间层级）并把权限显式设为 0700。
    /// createDirectory 不会修改已存在目录的权限，因此需要额外的 setAttributes。
    private static func ensureDirectory(_ url: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
}
