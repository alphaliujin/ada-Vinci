// ProcessSSHExecutor.swift
// 系统 ssh / ssh-keyscan 的进程执行器：参数数组启动、有界超时、流式收集输出。
//
// 密码通道：调用方提供 0600 FIFO 与密码时，本执行器在后台把密码写入 FIFO；
// ssh 通过随包 askpass helper 从 FIFO 读取。密码不进入 argv 与环境变量。

import Darwin
import Foundation

public struct ProcessSSHExecutor: SSHProcessRunning {
    public init() {}

    public func run(executable: URL,
                    arguments: [String],
                    environment: [String: String],
                    passwordFIFO: URL?,
                    password: String?,
                    stdin: Data?,
                    timeout: Duration,
                    onStdout: (@Sendable (Data) -> Void)?,
                    onStderr: (@Sendable (Data) -> Void)?,
                    maxCollectedBytes: Int?) async throws -> SSHProcessResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdout = StreamCollector()
        let stderr = StreamCollector()
        // stdout+stderr 共享同一个字节预算（与 execengine 的合并预算语义一致）。
        let budget = OutputBudget(limit: maxCollectedBytes)
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                stdout.finish()
            } else {
                let allowed = budget.take(chunk.count)
                if allowed > 0 {
                    let slice = chunk.prefix(allowed)
                    stdout.append(Data(slice))
                    onStdout?(Data(slice))
                }
            }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                stderr.finish()
            } else {
                let allowed = budget.take(chunk.count)
                if allowed > 0 {
                    let slice = chunk.prefix(allowed)
                    stderr.append(Data(slice))
                    onStderr?(Data(slice))
                }
            }
        }

        do {
            try process.run()
        } catch {
            throw DirectLoginError.sshFailure(
                "无法启动 \(executable.lastPathComponent)：\(error.localizedDescription)")
        }
        if let stdin, !stdin.isEmpty {
            // 大块 stdin 在后台写入；进程提前退出导致的 EPIPE 属正常现象。
            DispatchQueue.global(qos: .utility).async {
                let handle = stdinPipe.fileHandleForWriting
                do { try handle.write(contentsOf: stdin) } catch {}
                try? handle.close()
            }
        } else {
            // ssh 不需要 stdin；立即关闭让对端读到 EOF。
            try? stdinPipe.fileHandleForWriting.close()
        }

        let writer: Task<Void, Never>?
        if let passwordFIFO, let password {
            writer = Task.detached {
                await Self.writePassword(password, to: passwordFIFO, within: timeout)
            }
        } else {
            writer = nil
        }

        let outcome = await Self.waitForExit(process, timeout: timeout)

        writer?.cancel()
        if case .cancelled = outcome {
            await Self.waitForCollectors(stdout, stderr, seconds: 0.5)
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            throw CancellationError()
        }
        await Self.waitForCollectors(stdout, stderr, seconds: 2)
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil

        // SIGKILL 后进程可能尚未被 Foundation 回收，此时 reading
        // terminationStatus 会抛 NSInvalidArgumentException；有界等它退出，
        // 仍未退出就用 -1 作为未知退出码（timedOut 已经标记）。
        let exitCode: Int32
        if process.isRunning {
            exitCode = -1
        } else {
            exitCode = process.terminationStatus
        }
        return SSHProcessResult(exitCode: exitCode,
                                stdout: stdout.data,
                                stderr: stderr.data,
                                timedOut: outcome == .timedOut,
                                truncated: budget.wasTruncated)
    }

    // MARK: - 私有实现

    private enum WaitOutcome: Equatable {
        case exited
        case timedOut
        case cancelled
    }

    /// 有界等待退出；超时或 Task 取消都会终止本地进程。
    private static func waitForExit(_ process: Process,
                                    timeout: Duration) async -> WaitOutcome {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while process.isRunning {
            if Task.isCancelled {
                await Self.terminate(process)
                return .cancelled
            }
            if ContinuousClock.now >= deadline {
                await Self.terminate(process)
                return .timedOut
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return .exited
    }

    /// SIGTERM → 2 秒宽限 → SIGKILL。
    private static func terminate(_ process: Process) async {
        process.terminate()
        let grace = ContinuousClock.now.advanced(by: .seconds(2))
        while process.isRunning, ContinuousClock.now < grace {
            try? await Task.sleep(for: .milliseconds(20))
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            // 给 Foundation 的 Process 状态更新留出有界时间；调用方随后读取
            // isRunning/terminationStatus，不能依赖 SIGKILL 后立即已回收。
            let killDeadline = ContinuousClock.now.advanced(by: .seconds(1))
            while process.isRunning, ContinuousClock.now < killDeadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    private static func waitForCollectors(_ stdout: StreamCollector,
                                          _ stderr: StreamCollector,
                                          seconds: TimeInterval) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < deadline {
            if stdout.isFinished, stderr.isFinished { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// 把密码写入 FIFO。调用方（ssh）尚未打开读端时 O_NONBLOCK 返回 ENXIO，
    /// 短暂重试；进程结束/取消后由调用方取消本任务。
    private static func writePassword(_ password: String,
                                      to fifo: URL,
                                      within timeout: Duration) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let payload = Data((password + "\n").utf8)
        while ContinuousClock.now < deadline, !Task.isCancelled {
            let fd = open(fifo.path, O_WRONLY | O_NONBLOCK)
            if fd >= 0 {
                payload.withUnsafeBytes { buffer in
                    guard let base = buffer.baseAddress else { return }
                    var offset = 0
                    while offset < buffer.count {
                        let written = write(fd, base.advanced(by: offset),
                                            buffer.count - offset)
                        if written <= 0 { break }
                        offset += written
                    }
                }
                close(fd)
                return
            }
            if errno != ENXIO { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// 线程安全的输出收集器；readabilityHandler 在任意队列回调。
private final class StreamCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()
    private var finished = false

    func append(_ chunk: Data) {
        lock.lock()
        storage.append(chunk)
        lock.unlock()
    }

    func finish() {
        lock.lock()
        finished = true
        lock.unlock()
    }

    var data: Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }
}

/// stdout+stderr 合并字节预算：超限后继续读空管道，但不再收集/转发。
private final class OutputBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int
    private(set) var wasTruncated = false

    init(limit: Int?) {
        self.remaining = limit ?? Int.max
    }

    /// 返回本次允许保留的字节数（可能为 0）；超限时永久标记截断。
    func take(_ count: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard !wasTruncated else { return 0 }
        if count <= remaining {
            remaining -= count
            return count
        }
        let allowed = remaining
        remaining = 0
        wasTruncated = true
        return allowed
    }
}
