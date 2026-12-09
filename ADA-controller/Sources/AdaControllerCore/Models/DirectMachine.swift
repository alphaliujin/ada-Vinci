// DirectMachine.swift
// 直连被控机器的非敏感描述（config.json 持久化）。
//
// 不包含密码或私钥：密码按 id 单独存 Keychain（SecretAccounts.directSSHPassword），
// 私钥内容从不进入本应用。usesPassword 只记录用户选择的认证方式。

import Foundation

/// 一台通过 SSH 直连的被控机器。
public struct DirectMachine: Codable, Equatable, Sendable, Identifiable {
    /// 稳定标识：会话绑定与 Keychain 密码都按它关联，重命名不改变身份。
    public var id: UUID
    /// 机器路由名（会话绑定与工具参数 machine 使用）。
    public var name: String
    /// 主机名或 IP 字面量（不做 DNS 解析）。
    public var host: String
    /// SSH 端口；nil 表示使用系统 ssh 默认值。
    public var port: Int?
    /// 登录用户；nil 表示使用系统 ssh 配置/当前用户。
    public var user: String?
    /// 身份文件路径；nil 表示使用 ssh-agent / ~/.ssh/config。
    public var identityFile: String?
    /// 是否使用密码认证（密码存 Keychain，绝不在此结构体中）。
    public var usesPassword: Bool

    public init(id: UUID = UUID(),
                name: String,
                host: String,
                port: Int? = nil,
                user: String? = nil,
                identityFile: String? = nil,
                usesPassword: Bool = false) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.user = user
        self.identityFile = identityFile
        self.usesPassword = usesPassword
    }
}
