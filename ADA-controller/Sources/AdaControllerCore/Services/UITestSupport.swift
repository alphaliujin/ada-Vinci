// UITestSupport.swift
// 仅 DEBUG 构建存在的 UI 测试替身：让 XCUITest 在不发起真实网络/SSH 的情况下
// 驱动登录与主机密钥变化流程。生产 Release 构建不包含本文件的内容。

#if DEBUG

import Foundation

/// 由 `ADA_CONTROLLER_UITEST_SSH` 选择结果的假 SSH 验证器。
public final class UITestDirectVerifier: DirectSSHVerifying, DirectMachineChecking,
                                         DirectHostTrusting, @unchecked Sendable {
    public enum Mode: String, Sendable {
        case success
        case failure
        case hostKey
        /// 验证耗时 5 秒成功：用于“验证中取消不得登记”的 UI 测试。
        case slow
        /// 第一次验证报主机密钥冲突；用户确认新指纹后第二次成功。
        case hostKeyOnce
    }

    private let mode: Mode
    private let lock = NSLock()
    private var verifyCalls = 0

    public init(mode: Mode) {
        self.mode = mode
    }

    public func verify(_ machine: DirectMachine, password: String?) async throws -> DirectPlatform {
        switch mode {
        case .success:
            return .linux
        case .failure:
            throw DirectLoginError.authenticationFailed
        case .hostKey:
            throw DirectLoginError.hostKeyConflict
        case .slow:
            try await Task.sleep(for: .seconds(5))
            try Task.checkCancellation()
            return .linux
        case .hostKeyOnce:
            let call = lock.withLock { () -> Int in
                verifyCalls += 1
                return verifyCalls
            }
            if call == 1 { throw DirectLoginError.hostKeyConflict }
            return .linux
        }
    }

    public func check(_ machine: DirectMachine, password: String?) async throws -> DirectPlatform {
        try await verify(machine, password: password)
    }

    public func pendingHostIdentities(_ machine: DirectMachine,
                                      replacingStored: Bool) async throws -> [HostIdentity] {
        guard mode == .hostKeyOnce, replacingStored else { return [] }
        return [HostIdentity(host: machine.host,
                             keyType: "ssh-ed25519",
                             fingerprint: "SHA256:uitest-fingerprint",
                             knownHostsLine: "\(machine.host) ssh-ed25519 "
                                 + "AAAAC3NzaC1lZDI1NTE5AAAAIExample")]
    }

    public func trustHosts(_ identities: [HostIdentity]) throws {}
    public func forgetHosts(_ machine: DirectMachine) throws {}
}

#endif
