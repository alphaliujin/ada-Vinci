// DirectSSHRunner.swift
// 面向直连工具的通用 SSH 执行：应用自有的 known_hosts、密码 FIFO、有界超时。
//
// 与登录验证共用同一套安全约束：
// - StrictHostKeyChecking=yes，不新增信任；
// - 密码不进入 argv/环境变量/磁盘脚本，经 0600 FIFO 交给随包 askpass；
// - 远端命令统一包裹 `/bin/sh -c '<script>'`，不依赖登录 shell 类型。

import Darwin
import Foundation

public struct DirectSSHRunner: Sendable {
    private let executor: any SSHProcessRunning
    private let knownHostsURL: URL
    private let sshURL: URL
    private let askpassURL: URL?
    private let passwordFIFODirectory: URL

    public init(executor: any SSHProcessRunning = ProcessSSHExecutor(),
                knownHostsURL: URL = AppPaths.sshKnownHostsURL,
                sshURL: URL = URL(fileURLWithPath: "/usr/bin/ssh"),
                askpassURL: URL? = nil,
                passwordFIFODirectory: URL = AppPaths.sshDirectory) {
        self.executor = executor
        self.knownHostsURL = knownHostsURL
        self.sshURL = sshURL
        self.askpassURL = askpassURL
        self.passwordFIFODirectory = passwordFIFODirectory
    }

    public func run(machine: DirectMachine,
                    password: String?,
                    script: String,
                    stdin: Data? = nil,
                    timeout: Duration = .seconds(30),
                    onStdout: (@Sendable (Data) -> Void)? = nil,
                    onStderr: (@Sendable (Data) -> Void)? = nil,
                    maxCollectedBytes: Int? = nil) async throws -> SSHProcessResult {
        // 防御纵深：即使机器绕过配置校验，也不允许把 - 开头的值交给 ssh 当选项。
        try validate(machine)
        var arguments = ["-o", "BatchMode=" + (password == nil ? "yes" : "no"),
                         "-o", "ConnectTimeout=10",
                         "-o", "StrictHostKeyChecking=yes",
                         "-o", SSHOptions.option("UserKnownHostsFile", knownHostsURL.path),
                         "-o", "GlobalKnownHostsFile=/dev/null",
                         "-o", "NumberOfPasswordPrompts=1"]
        if password != nil {
            arguments += ["-o", "PreferredAuthentications=password,keyboard-interactive"]
        }
        if let identity = machine.identityFile {
            arguments += ["-i", identity]
        }
        if let port = machine.port {
            arguments += ["-p", String(port)]
        }
        let destination = machine.user.map { "\($0)@\(machine.host)" } ?? machine.host
        arguments.append(destination)
        arguments.append("/bin/sh -c " + POSIXShell.quote(script))

        var environment: [String: String] = [
            "HOME": NSHomeDirectory(),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "en_US.UTF-8",
        ]
        if let agent = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] {
            environment["SSH_AUTH_SOCK"] = agent
        }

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
                                      stdin: stdin,
                                      timeout: timeout,
                                      onStdout: onStdout,
                                      onStderr: onStderr,
                                      maxCollectedBytes: maxCollectedBytes)
    }

    private func validate(_ machine: DirectMachine) throws {
        let host = machine.host
        guard !host.isEmpty, !host.hasPrefix("-"),
              host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw DirectLoginError.invalidMachine("主机地址无效：「\(host)」")
        }
        if let user = machine.user {
            guard !user.isEmpty, !user.hasPrefix("-"), !user.contains("@"),
                  user.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
                throw DirectLoginError.invalidMachine("用户名无效：「\(user)」")
            }
        }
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
