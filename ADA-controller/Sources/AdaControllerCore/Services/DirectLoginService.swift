// DirectLoginService.swift
// 直连 SSH 登录验证：用固定的只读平台检查确认“能登录且远端是 Linux/macOS”。
//
// 安全约定：
// - 只执行固定的 `uname -s`（失败后再试 `cmd /c ver` 识别 Windows），不提供
//   接受任意命令的公共接口；
// - 使用应用自有的 known_hosts（StrictHostKeyChecking=yes）；首次连接先取指纹、
//   由注入的确认器决定是否信任，后台检查不会新增信任；
// - 密码不进入 argv、环境变量或磁盘脚本：通过 0600 FIFO 与随包 askpass helper
//   传给 ssh（helper 只回答密码提示）；
// - 错误消息经全局掩码并截断，绝不含密码。

import CryptoKit
import Foundation

/// 经 SSH 验证可用的远端平台。
public enum DirectPlatform: String, Sendable, Equatable {
    case linux
    case darwin
}

/// 首次连接时展示给用户的主机身份。
public struct HostIdentity: Sendable, Equatable {
    public var host: String
    public var keyType: String
    /// 例如 `SHA256:...`。
    public var fingerprint: String
    /// known_hosts 格式的原始行（已含 host 前缀）。
    public var knownHostsLine: String

    public init(host: String, keyType: String, fingerprint: String,
                knownHostsLine: String) {
        self.host = host
        self.keyType = keyType
        self.fingerprint = fingerprint
        self.knownHostsLine = knownHostsLine
    }
}

/// 直连登录失败的类型（消息为中文、可操作，绝不含密码）。
public enum DirectLoginError: Error, Equatable, Sendable {
    case authenticationFailed
    case hostKeyConflict
    case timedOut
    case unsupportedPlatform
    case fingerprintNotConfirmed
    case passwordRequired
    case invalidMachine(String)
    case sshFailure(String)
}

extension DirectLoginError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .authenticationFailed:
            return "SSH 认证失败：请检查用户名、密码或密钥。"
        case .hostKeyConflict:
            return "主机密钥与已记录的指纹不一致，已拒绝连接。"
                + "请确认主机身份；如确实更换过密钥，请删除该直连机器后重新添加。"
        case .timedOut:
            return "SSH 连接超时：请检查网络或端口。"
        case .unsupportedPlatform:
            return "暂不支持 Windows 直连：目前仅支持 Linux 与 macOS。"
        case .fingerprintNotConfirmed:
            return "未确认主机指纹，已取消连接。"
        case .passwordRequired:
            return "该直连机器使用密码认证，但尚未提供密码。"
        case .invalidMachine(let message):
            return message
        case .sshFailure(let message):
            return message
        }
    }
}

/// 一次 SSH/密钥扫描进程的结果。
public struct SSHProcessResult: Sendable, Equatable {
    public var exitCode: Int32
    public var stdout: Data
    public var stderr: Data
    public var timedOut: Bool
    /// 是否因调用方给出的字节上限而截断。
    public var truncated: Bool

    public init(exitCode: Int32, stdout: Data, stderr: Data,
                timedOut: Bool, truncated: Bool = false) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
        self.truncated = truncated
    }
}

/// 可注入的进程执行器：参数数组启动，绝不经过本地 shell。
public protocol SSHProcessRunning: Sendable {
    func run(executable: URL,
             arguments: [String],
             environment: [String: String],
             passwordFIFO: URL?,
             password: String?,
             stdin: Data?,
             timeout: Duration,
             onStdout: (@Sendable (Data) -> Void)?,
             onStderr: (@Sendable (Data) -> Void)?,
             maxCollectedBytes: Int?) async throws -> SSHProcessResult
}

/// 登记流程依赖的验证能力。
public protocol DirectSSHVerifying: Sendable {
    func verify(_ machine: DirectMachine, password: String?) async throws -> DirectPlatform
}

/// 首次连接的主机信任：UI 先取得指纹供用户确认，确认后再写入应用自有 known_hosts。
public protocol DirectHostTrusting: Sendable {
    func pendingHostIdentities(_ machine: DirectMachine) async throws -> [HostIdentity]
    /// replacingStored=true 时忽略已记录条目，强制重新扫描（用于密钥变化后的显式更新）。
    func pendingHostIdentities(_ machine: DirectMachine,
                               replacingStored: Bool) async throws -> [HostIdentity]
    /// 写入指纹；同名主机的旧记录会被替换（调用方必须已经让用户确认新指纹）。
    func trustHosts(_ identities: [HostIdentity]) throws
    /// 删除该主机在应用 known_hosts 中的记录（删除直连机器时调用）。
    func forgetHosts(_ machine: DirectMachine) throws
}

public extension DirectHostTrusting {
    func pendingHostIdentities(_ machine: DirectMachine) async throws -> [HostIdentity] {
        try await pendingHostIdentities(machine, replacingStored: false)
    }

    /// 默认不清理（测试替身等）；生产实现会删除同名主机记录。
    func forgetHosts(_ machine: DirectMachine) throws {}
}

/// 用系统 OpenSSH 验证直连机器。
public struct DirectLoginService: DirectSSHVerifying, DirectMachineChecking, DirectHostTrusting {
    public typealias HostKeyConfirmer = @Sendable ([HostIdentity]) async -> Bool

    private let executor: any SSHProcessRunning
    private let knownHostsURL: URL
    private let sshURL: URL
    private let sshKeyscanURL: URL
    private let askpassURL: URL?
    private let passwordFIFODirectory: URL
    private let confirmer: HostKeyConfirmer

    public init(executor: any SSHProcessRunning = ProcessSSHExecutor(),
                knownHostsURL: URL = AppPaths.sshKnownHostsURL,
                sshURL: URL = URL(fileURLWithPath: "/usr/bin/ssh"),
                sshKeyscanURL: URL = URL(fileURLWithPath: "/usr/bin/ssh-keyscan"),
                askpassURL: URL? = nil,
                passwordFIFODirectory: URL = AppPaths.sshDirectory,
                hostKeyConfirmer: @escaping HostKeyConfirmer = { _ in false }) {
        self.executor = executor
        self.knownHostsURL = knownHostsURL
        self.sshURL = sshURL
        self.sshKeyscanURL = sshKeyscanURL
        self.askpassURL = askpassURL
        self.passwordFIFODirectory = passwordFIFODirectory
        self.confirmer = hostKeyConfirmer
    }

    public func verify(_ machine: DirectMachine, password: String?) async throws -> DirectPlatform {
        try Task.checkCancellation()
        try validate(machine)
        if machine.usesPassword, password?.isEmpty != false {
            throw DirectLoginError.passwordRequired
        }
        try await ensureHostTrusted(machine)

        let first = try await run(machine: machine,
                                  remoteCommand: "/bin/sh -c 'uname -s'",
                                  password: password,
                                  timeout: .seconds(20))
        try Task.checkCancellation()
        if first.timedOut { throw DirectLoginError.timedOut }
        if Self.isHostKeyConflict(first) { throw DirectLoginError.hostKeyConflict }
        // 认证失败绝不能触发 Windows 二次探测（那会变成一次额外登录尝试）。
        if Self.isAuthenticationFailure(first) { throw DirectLoginError.authenticationFailed }
        if Self.isConnectionFailure(first) {
            throw DirectLoginError.sshFailure(Self.sanitized(first))
        }
        if let platform = Self.platform(from: first.stdout) {
            return platform
        }

        let windowsProbe = try await run(machine: machine,
                                         remoteCommand: "cmd /c ver",
                                         password: password,
                                         timeout: .seconds(20))
        if windowsProbe.timedOut { throw DirectLoginError.timedOut }
        if Self.isHostKeyConflict(windowsProbe) { throw DirectLoginError.hostKeyConflict }
        if Self.isAuthenticationFailure(windowsProbe) { throw DirectLoginError.authenticationFailed }
        let windowsOutput = String(decoding: windowsProbe.stdout, as: UTF8.self)
        if windowsOutput.range(of: "Microsoft Windows", options: .caseInsensitive) != nil {
            throw DirectLoginError.unsupportedPlatform
        }
        throw DirectLoginError.sshFailure(Self.sanitized(first))
    }

    /// 后台状态检查：固定只读命令、20 秒超时（密码认证在慢速/旧版 sshd 上
    /// 可能超过 8 秒；ConnectTimeout 为 10 秒，探活超时必须不小于它）；
    /// 不获取指纹、不新增任何信任。
    public func check(_ machine: DirectMachine, password: String?) async throws -> DirectPlatform {
        try Task.checkCancellation()
        try validate(machine)
        if machine.usesPassword, password?.isEmpty != false {
            throw DirectLoginError.passwordRequired
        }
        let result = try await run(machine: machine,
                                   remoteCommand: "/bin/sh -c 'uname -s'",
                                   password: password,
                                   timeout: .seconds(20))
        if result.timedOut { throw DirectLoginError.timedOut }
        if Self.isHostKeyConflict(result) { throw DirectLoginError.hostKeyConflict }
        if Self.isAuthenticationFailure(result) { throw DirectLoginError.authenticationFailed }
        // sshd 暂不可达等瞬态连接失败 → 普通离线，不得暂停自动重试。
        if Self.isConnectionFailure(result) {
            throw DirectLoginError.sshFailure(Self.sanitized(result))
        }
        if let platform = Self.platform(from: result.stdout) { return platform }
        // 后台检查不再发起 Windows 二次登录；无法识别的平台按配置问题处理。
        throw DirectLoginError.unsupportedPlatform
    }

    // MARK: - 信任与运行

    private func ensureHostTrusted(_ machine: DirectMachine) async throws {
        let identities = try await pendingHostIdentities(machine)
        guard !identities.isEmpty else { return }
        guard await confirmer(identities) else {
            throw DirectLoginError.fingerprintNotConfirmed
        }
        try trustHosts(identities)
    }

    /// 返回未知主机的待确认身份；已信任且未强制重扫时返回空数组（不发起 keyscan）。
    public func pendingHostIdentities(_ machine: DirectMachine,
                                      replacingStored: Bool) async throws -> [HostIdentity] {
        try Task.checkCancellation()
        try validate(machine)
        let pattern = Self.hostPattern(machine)
        if !replacingStored, Self.knownHostsContains(pattern, at: knownHostsURL) { return [] }
        return try await scanHostKeys(machine)
    }

    /// 用户确认后写入应用自有的 known_hosts（0600）；同名主机的旧记录先被移除，
    /// 因此这里只能由“用户确认了新指纹”的路径调用。
    public func trustHosts(_ identities: [HostIdentity]) throws {
        guard !identities.isEmpty else { return }
        let patterns = Set(identities.map(\.host))
        try Self.removeKnownHostsLines(matching: patterns, at: knownHostsURL)
        try Self.appendKnownHosts(identities.map(\.knownHostsLine), to: knownHostsURL)
    }

    /// 删除本机在应用 known_hosts 中的记录；不存在时是空操作。
    public func forgetHosts(_ machine: DirectMachine) throws {
        try Self.removeKnownHostsLines(matching: [Self.hostPattern(machine)],
                                       at: knownHostsURL)
    }

    private func scanHostKeys(_ machine: DirectMachine) async throws -> [HostIdentity] {
        var arguments = ["-T", "5"]
        if let port = machine.port, port != 22 {
            arguments += ["-p", String(port)]
        }
        arguments.append(machine.host)
        let scanned = try await executor.run(executable: sshKeyscanURL,
                                             arguments: arguments,
                                             environment: Self.baseEnvironment(),
                                             passwordFIFO: nil,
                                             password: nil,
                                             stdin: nil,
                                             timeout: .seconds(8),
                                             onStdout: nil,
                                             onStderr: nil,
                                             maxCollectedBytes: nil)
        if scanned.timedOut { throw DirectLoginError.timedOut }
        let lines = String(decoding: scanned.stdout, as: UTF8.self)
            .split(separator: "\n")
            .map(String.init)
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        guard !lines.isEmpty else {
            throw DirectLoginError.sshFailure("无法获取主机密钥：请检查主机地址与端口。")
        }
        let identities = lines.compactMap(Self.identity(from:))
        guard identities.count == lines.count else {
            throw DirectLoginError.sshFailure("主机密钥格式无法识别，已取消连接。")
        }
        return identities
    }

    private func run(machine: DirectMachine, remoteCommand: String,
                     password: String?, timeout: Duration) async throws -> SSHProcessResult {
        var arguments = ["-o", "BatchMode=" + (password == nil ? "yes" : "no"),
                         "-o", "ConnectTimeout=10",
                         "-o", "StrictHostKeyChecking=yes",
                         "-o", SSHOptions.option("UserKnownHostsFile", knownHostsURL.path),
                         "-o", "GlobalKnownHostsFile=/dev/null",
                         "-o", "NumberOfPasswordPrompts=1"]
        if password != nil {
            arguments += ["-o", "PreferredAuthentications=password,keyboard-interactive"]
            if let identity = machine.identityFile {
                arguments += ["-i", identity]
            }
        } else if let identity = machine.identityFile {
            arguments += ["-i", identity]
        }
        if let port = machine.port {
            arguments += ["-p", String(port)]
        }
        arguments.append(Self.destination(machine))
        arguments.append(remoteCommand)

        var environment = Self.baseEnvironment()
        var fifo: URL?
        if let password, password.isEmpty == false, let askpassURL {
            environment["SSH_ASKPASS"] = askpassURL.path
            environment["SSH_ASKPASS_REQUIRE"] = "force"
            environment["DISPLAY"] = ":0"
            let fifoURL = try Self.makePasswordFIFO(in: passwordFIFODirectory)
            fifo = fifoURL
            environment["ADA_SSH_ASKPASS_FIFO"] = fifoURL.path
        }
        defer {
            if let fifo { unlink(fifo.path) }
        }
        return try await executor.run(executable: sshURL,
                                      arguments: arguments,
                                      environment: environment,
                                      passwordFIFO: fifo,
                                      password: password,
                                      stdin: nil,
                                      timeout: timeout,
                                      onStdout: nil,
                                      onStderr: nil,
                                      maxCollectedBytes: nil)
    }

    // MARK: - 校验与解析

    private func validate(_ machine: DirectMachine) throws {
        let host = machine.host
        guard !host.isEmpty, !host.hasPrefix("-") else {
            throw DirectLoginError.invalidMachine("主机地址无效：「\(host)」")
        }
        if let user = machine.user, user.isEmpty || user.hasPrefix("-") {
            throw DirectLoginError.invalidMachine("用户名无效：「\(user)」")
        }
    }

    private static func destination(_ machine: DirectMachine) -> String {
        if let user = machine.user, !user.isEmpty { return "\(user)@\(machine.host)" }
        return machine.host
    }

    private static func hostPattern(_ machine: DirectMachine) -> String {
        if let port = machine.port, port != 22 { return "[\(machine.host)]:\(port)" }
        return machine.host
    }

    private static func platform(from stdout: Data) -> DirectPlatform? {
        let text = String(decoding: stdout, as: UTF8.self)
        let lines = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" })
        guard let last = lines.reversed().first(where: { !$0.isEmpty }) else { return nil }
        switch last {
        case "Linux": return .linux
        case "Darwin": return .darwin
        default: return nil
        }
    }

    private static func isHostKeyConflict(_ result: SSHProcessResult) -> Bool {
        let text = String(decoding: result.stderr, as: UTF8.self).lowercased()
        return text.contains("host key verification failed")
            || text.contains("remote host identification has changed")
            || text.contains("host key for")
    }

    private static func isAuthenticationFailure(_ result: SSHProcessResult) -> Bool {        let text = String(decoding: result.stderr, as: UTF8.self).lowercased()
        return text.contains("permission denied")
            || text.contains("authentication failed")
            || text.contains("no supported authentication methods")
            || text.contains("too many authentication failures")
    }

    /// ssh 传输层失败（exit 255）中的瞬态网络错误；区别于平台/配置问题。
    private static func isConnectionFailure(_ result: SSHProcessResult) -> Bool {
        guard result.exitCode == 255 else { return false }
        let text = String(decoding: result.stderr, as: UTF8.self).lowercased()
        let markers = ["connection refused", "could not resolve hostname",
                       "no route to host", "connection timed out",
                       "network is unreachable", "connection reset by peer",
                       "operation timed out"]
        return markers.contains { text.contains($0) }
    }

    private static func sanitized(_ result: SSHProcessResult) -> String {
        let text = String(decoding: result.stderr, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return "SSH 连接失败（退出码 \(result.exitCode)）。"
        }
        let masked = SecretMasker.mask(text)
        return "SSH 连接失败：" + String(masked.prefix(600))
    }

    private static func baseEnvironment() -> [String: String] {
        var environment = ["HOME": NSHomeDirectory(),
                           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                           "LANG": "en_US.UTF-8"]
        if let agent = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] {
            environment["SSH_AUTH_SOCK"] = agent
        }
        return environment
    }

    private static func knownHostsContains(_ pattern: String, at url: URL) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        for line in text.split(separator: "\n") where !line.hasPrefix("#") {
            let fields = line.split(separator: " ", maxSplits: 1)
            guard let hosts = fields.first else { continue }
            if hosts.split(separator: ",").contains(where: { $0 == Substring(pattern) }) {
                return true
            }
        }
        return false
    }

    private static func identity(from line: String) -> HostIdentity? {
        let fields = line.split(separator: " ")
        guard fields.count >= 3,
              let keyData = Data(base64Encoded: String(fields[2])) else { return nil }
        let digest = SHA256.hash(data: keyData)
        let fingerprint = "SHA256:" + Data(digest).base64EncodedString()
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))
        return HostIdentity(host: String(fields[0]), keyType: String(fields[1]),
                            fingerprint: fingerprint, knownHostsLine: line)
    }

    private static func appendKnownHosts(_ lines: [String], to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: directory.path)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil,
                                           attributes: [.posixPermissions: 0o600])
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
    }

    /// 删除 host 字段匹配任一 patterns 的行；文件不存在或无匹配返回 false。
    @discardableResult
    private static func removeKnownHostsLines(matching patterns: Set<String>,
                                              at url: URL) throws -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var kept: [String] = []
        var removed = false
        for line in lines {
            if !line.hasPrefix("#"),
               let hosts = line.split(separator: " ", maxSplits: 1).first {
                let entries = hosts.split(separator: ",").map(String.init)
                if entries.contains(where: { patterns.contains($0) }) {
                    removed = true
                    continue
                }
            }
            kept.append(String(line))
        }
        guard removed else { return false }
        var output = kept.joined(separator: "\n")
        if !output.isEmpty, !output.hasSuffix("\n") { output += "\n" }
        try writeKnownHosts(output, to: url)
        return true
    }

    private static func writeKnownHosts(_ text: String, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: directory.path)
        try Data(text.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                              ofItemAtPath: url.path)
    }

    private static func makePasswordFIFO(in directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: directory.path)
        let url = directory.appendingPathComponent("askpass-\(UUID().uuidString).fifo")
        guard mkfifo(url.path, 0o600) == 0 else {
            throw DirectLoginError.sshFailure("无法创建密码通道。")
        }
        return url
    }
}
