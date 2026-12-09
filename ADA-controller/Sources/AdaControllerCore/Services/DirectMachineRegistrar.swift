// DirectMachineRegistrar.swift
// 直连机器的登记流程：先验证 SSH 可用，再写密码与配置；任何失败都回滚。
//
// 顺序（与设计文档一致）：
// 1. 认证前校验名称/主机/端口，防止把坏配置交给 ssh 或写入磁盘；
// 2. 验证成功后才写 Keychain 密码；
// 3. 配置原子保存；保存失败回滚密码，清理失败要显式报告；
// 4. 取消的验证不得提交（验证返回后再次检查取消状态）。

import Foundation

/// 登记流程特有的失败。
public enum DirectRegistrationError: Error, Equatable, Sendable {
    case missingPassword
    case cleanupFailed(String)
}

extension DirectRegistrationError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .missingPassword:
            return "该直连机器使用密码认证，但未填写密码。"
        case .cleanupFailed(let message):
            return message
        }
    }
}

/// 验证 + 持久化直连机器。
public struct DirectMachineRegistrar: Sendable {
    private let configStore: ConfigStore
    private let secretStore: any SecretStoring
    private let verifier: any DirectSSHVerifying

    public init(configStore: ConfigStore,
                secretStore: any SecretStoring,
                verifier: any DirectSSHVerifying) {
        self.configStore = configStore
        self.secretStore = secretStore
        self.verifier = verifier
    }

    /// 验证并登记一台直连机器，返回新的配置。
    /// - Parameters:
    ///   - machine: 待登记的机器（不包含密码）。
    ///   - password: 密码认证时的密码；其他认证方式忽略。
    ///   - current: 保存瞬间的当前配置（调用方传入，避免覆盖并发改动）。
    public func add(_ machine: DirectMachine,
                    password: String?,
                    current: AppConfig) async throws -> AppConfig {
        try Task.checkCancellation()
        if machine.usesPassword, password?.isEmpty != false {
            throw DirectRegistrationError.missingPassword
        }

        var candidate = current
        candidate.directMachines.append(machine)
        // 认证前先校验：名称冲突/非法输入不应产生任何登录尝试。
        try ConfigStore.validate(candidate)

        _ = try await verifier.verify(machine, password: machine.usesPassword ? password : nil)
        try Task.checkCancellation()

        // 持久化前再校验一次（调用方可能在此期间改过配置）。
        try ConfigStore.validate(candidate)

        let account = SecretAccounts.directSSHPassword(id: machine.id)
        if machine.usesPassword {
            do {
                try secretStore.set(password, account: account)
            } catch {
                throw DirectRegistrationError.cleanupFailed(
                    "保存 SSH 密码失败：\(error.localizedDescription)")
            }
        }

        do {
            try configStore.save(candidate)
        } catch {
            if machine.usesPassword {
                do {
                    try secretStore.set(nil, account: account)
                } catch let cleanupError {
                    throw DirectRegistrationError.cleanupFailed(
                        "配置保存失败，且清理 SSH 密码失败：\(cleanupError.localizedDescription)")
                }
            }
            throw error
        }
        return candidate
    }
}
