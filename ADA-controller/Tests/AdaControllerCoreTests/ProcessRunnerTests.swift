// ProcessRunnerTests.swift
// ProcessRunner 的契约测试（Process + Pipe + 并发读流 + 超时/退出语义）。
//
// 覆盖：
// - 正常退出：stdout 全量捕获、退出码 0、stderr 为空；
// - 非零退出：抛 .nonZeroExit(code:stderr:)，stderr 文本透传；
// - 超时：终止子进程并抛 .timedOut，不会永久挂起；
// - 1MB stderr 与 stdout 并发读取，不因 pipe 缓冲写满而死锁；
// - 启动不存在的可执行文件：抛 .launchFailed，绝不崩溃；
// - 提供 stdin 数据：写入后关闭 stdin，子进程读到 EOF。
//
// 所有可能挂起的调用都套 withTimeout，实现有缺陷时测试失败而不是卡死。

import Foundation
import XCTest
@testable import AdaControllerCore

final class ProcessRunnerTests: XCTestCase {

    /// 被测对象；无状态值类型，可安全复用。
    private let runner = ProcessRunner()

    // MARK: - 正常路径

    /// echo 正常退出：退出码 0、stdout 精确捕获、stderr 为空。
    func testEchoCapturesStdoutAndExitCode() async throws {
        let result = try await withTimeout(.seconds(3)) {
            try await self.runner.run(executable: URL(fileURLWithPath: "/bin/echo"),
                                      arguments: ["hello"])
        }

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout, Data("hello\n".utf8), "stdout 应完整捕获")
        XCTAssertEqual(result.stderr, Data(), "stderr 应为空")
    }

    /// 非零退出：抛 .nonZeroExit，携带退出码与 stderr 文本。
    func testNonZeroExitIsReported() async throws {
        do {
            _ = try await withTimeout(.seconds(3)) {
                try await self.runner.run(executable: URL(fileURLWithPath: "/bin/sh"),
                                          arguments: ["-c", "echo boom >&2; exit 3"])
            }
            XCTFail("非零退出应抛错")
        } catch {
            guard let runnerError = error as? ProcessRunnerError else {
                return XCTFail("应抛 ProcessRunnerError，实际：\(error)")
            }
            guard case .nonZeroExit(let code, let stderr) = runnerError else {
                return XCTFail("应为 nonZeroExit，实际：\(runnerError)")
            }
            XCTAssertEqual(code, 3)
            XCTAssertTrue(stderr.contains("boom"), "stderr 应透传，实际：\(stderr)")
        }
    }

    /// 超时：终止子进程（SIGTERM 后必要时 SIGKILL）并抛 .timedOut。
    func testTimeoutTerminatesChildAndThrowsTimedOut() async throws {
        let clock = ContinuousClock()
        let start = clock.now
        do {
            let result = try await withTimeout(.seconds(5)) {
                try await self.runner.run(executable: URL(fileURLWithPath: "/bin/sleep"),
                                          arguments: ["5"],
                                          timeout: 0.3)
            }
            XCTFail("应超时，实际返回：\(result)")
        } catch {
            XCTAssertEqual(error as? ProcessRunnerError, .timedOut)
        }
        let elapsed = clock.now - start
        XCTAssertLessThan(elapsed, .seconds(4), "超时路径应尽快返回，不应等待子进程自然结束")
    }

    /// 子进程向 stderr 写 1MB：stdout 与 stderr 必须并发读取，否则 pipe 写满死锁。
    func testStderrCapturedConcurrentlyWithoutDeadlock() async throws {
        let result = try await withTimeout(.seconds(10)) {
            try await self.runner.run(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "/usr/bin/head -c 1048576 /dev/zero 1>&2"],
                timeout: 10
            )
        }

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stderr.count, 1_048_576, "1MB stderr 应完整捕获且不死锁")
    }

    /// 启动不存在的可执行文件：抛 .launchFailed，绝不崩溃。
    func testLaunchFailureThrowsNotCrash() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let missing = dir.appendingPathComponent("no-such-binary")

        do {
            _ = try await withTimeout(.seconds(3)) {
                try await self.runner.run(executable: missing, timeout: 5)
            }
            XCTFail("不存在的可执行文件应抛错")
        } catch {
            guard let runnerError = error as? ProcessRunnerError else {
                return XCTFail("应抛 ProcessRunnerError，实际：\(error)")
            }
            guard case .launchFailed = runnerError else {
                return XCTFail("应为 launchFailed，实际：\(runnerError)")
            }
        }
    }

    // MARK: - stdin

    /// 提供 stdin 数据：写入后关闭，cat 读到 EOF 并原样回写。
    func testStdinDataIsWrittenAndClosed() async throws {
        let result = try await withTimeout(.seconds(3)) {
            try await self.runner.run(executable: URL(fileURLWithPath: "/bin/cat"),
                                      stdin: Data("hello stdin\n".utf8))
        }

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout, Data("hello stdin\n".utf8))
    }
}
