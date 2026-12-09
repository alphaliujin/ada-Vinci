// UITestSupport.swift
// 仅 DEBUG 构建存在的 UI 测试替身：让 XCUITest 在不发起真实网络/SSH 的情况下
// 驱动登录流程。生产 Release 构建不包含本文件的内容。

#if DEBUG

import Foundation

/// 由 `ADA_CONTROLLER_UITEST_SSH` 选择结果的假 SSH 验证器。
public struct UITestDirectVerifier: DirectSSHVerifying, DirectMachineChecking, DirectHostTrusting {
    public enum Mode: String, Sendable {
        case success
        case failure
        case hostKey
        /// 验证耗时 2 秒成功：用于“验证中取消不得登记”的 UI 测试。
        case slow
    }

    private let mode: Mode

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
        }
    }

    public func check(_ machine: DirectMachine, password: String?) async throws -> DirectPlatform {
        try await verify(machine, password: password)
    }

    public func pendingHostIdentities(_ machine: DirectMachine) async throws -> [HostIdentity] {
        []
    }

    public func trustHosts(_ identities: [HostIdentity]) throws {}
}

#endif
