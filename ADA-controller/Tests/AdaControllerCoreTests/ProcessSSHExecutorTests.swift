// ProcessSSHExecutorTests.swift
// 系统 SSH 执行器的取消语义：Task 取消必须尽快终止本地进程并抛 CancellationError。

import Foundation
import XCTest
@testable import AdaControllerCore

final class ProcessSSHExecutorTests: XCTestCase {
    func testCancellationTerminatesRunningProcess() async throws {
        let executor = ProcessSSHExecutor()
        let started = Date()
        let task = Task {
            try await executor.run(
                executable: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["3"],
                environment: ["HOME": NSHomeDirectory(), "PATH": "/bin:/usr/bin"],
                passwordFIFO: nil,
                password: nil,
                stdin: nil,
                timeout: .seconds(60),
                onStdout: nil,
                onStderr: nil,
                maxCollectedBytes: nil)
        }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("取消必须抛出 CancellationError")
        } catch is CancellationError {
            // 预期
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.5,
                          "取消后应在宽限期内终止进程，而不是等它自然退出")
    }

    func testTimeoutDoesNotCrashWhenProcessMustBeKilled() async throws {
        let executor = ProcessSSHExecutor()
        // 忽略 SIGTERM，强制走 SIGKILL 兜底；随后读取终止状态不能崩溃。
        let result = try await executor.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "trap '' TERM; exec /bin/sleep 5"],
            environment: ["HOME": NSHomeDirectory(), "PATH": "/bin:/usr/bin"],
            passwordFIFO: nil,
            password: nil,
            stdin: nil,
            timeout: .milliseconds(100),
            onStdout: nil,
            onStderr: nil,
            maxCollectedBytes: nil)
        XCTAssertTrue(result.timedOut)
    }
}
