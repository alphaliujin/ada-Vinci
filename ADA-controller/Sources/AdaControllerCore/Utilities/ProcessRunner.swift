// ProcessRunner.swift
// 子进程执行工具：Process + Pipe，并发读 stdout/stderr，支持超时与 stdin。
//
// 职责（设计文档 §6.5 / §6.8）：
// - 以参数数组启动已知可执行文件（绝不拼接 shell 字符串）；
// - stdout / stderr 各用一条 readabilityHandler 并发读入内存缓冲：
//   两条流各自被读走，任何一条写满 pipe 都不会阻塞另一条（1MB 级别的
//   stderr 也不会死锁，见 ProcessRunnerTests）；
// - stdin：调用方提供 Data 时写入后立即关闭；未提供时也接一条空 pipe 并关闭，
//   使子进程立刻读到 EOF（避免意外继承宿主进程的交互式 stdin）；
// - 超时（timeout > 0）：terminate() 发 SIGTERM，短暂等待仍未退出则
//   kill(pid, SIGKILL)；浏览器进程树中的父进程被杀后，持有 pipe 的后代
//   最多只会让收尾等待走完有界预算，不会让调用永久挂起；
// - 非零退出抛 .nonZeroExit（携带 stderr 文本）；启动失败抛 .launchFailed；
//   超时抛 .timedOut；本类型没有任何可崩溃分支（无 try! / as!）。
//
// 并发实现说明：Process.terminationHandler 与超时计时器通过一个加锁的
// 「一次结果盒」竞速，谁先到达谁生效；stdout/stderr 收集器同样以 NSLock
// 保护，readabilityHandler 在任意队列回调都安全。run 内部只使用 await
// 与短轮询（Task.sleep），不调用 waitUntilExit 之类会阻塞线程的 API。

import Darwin
import Foundation

/// 一次进程运行的结果（值语义，可跨并发传递）。
public struct ProcessResult: Equatable, Sendable {
    /// 子进程退出码（0 表示成功）。
    public var exitCode: Int32
    /// 完整的 stdout 字节。
    public var stdout: Data
    /// 完整的 stderr 字节。
    public var stderr: Data

    /// 逐字段构造。
    public init(exitCode: Int32, stdout: Data, stderr: Data) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// ProcessRunner 的失败形态。
public enum ProcessRunnerError: Error, Equatable, Sendable {
    /// 无法启动子进程（文件不存在 / 不可执行等）；String 为系统错误描述。
    case launchFailed(String)
    /// 超过 timeout 仍未退出（已尝试终止）。
    case timedOut
    /// 子进程以非零码退出；stderr 为完整 stderr 文本。
    case nonZeroExit(code: Int32, stderr: String)
}

/// 子进程执行器（无状态，可安全复用）。
public struct ProcessRunner: Sendable {

    /// 创建执行器；无配置项。
    public init() {}

    /// 运行一个子进程并等待其结束。
    ///
    /// - Parameters:
    ///   - executable: 可执行文件的绝对路径（作为进程可执行文件，不经过 shell）。
    ///   - arguments: 参数数组（原样传给子进程）。
    ///   - environment: 环境变量；nil 表示继承当前进程（ProcessInfo）；
    ///     非 nil 时按给定字典使用（本类型不做任何清理/叠加）。
    ///   - currentDirectory: 子进程工作目录；nil 表示继承当前进程。
    ///   - timeout: 秒；> 0 时生效，到期终止子进程并抛 .timedOut；<= 0 表示不限制。
    ///   - stdin: 可选的标准输入；写入后立即关闭 stdin。nil 时接一条空 pipe 并关闭。
    /// - Returns: 退出码与完整 stdout/stderr。
    /// - Throws: `ProcessRunnerError`（launchFailed / timedOut / nonZeroExit）。
    public func run(executable: URL,
                    arguments: [String] = [],
                    environment: [String: String]? = nil,
                    currentDirectory: URL? = nil,
                    timeout: TimeInterval = 30,
                    stdin: Data? = nil) async throws -> ProcessResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        // nil = 继承当前进程环境；非 nil = 原样使用（清理由调用方负责）。
        if let environment {
            process.environment = environment
        }
        if let currentDirectory {
            process.currentDirectoryURL = currentDirectory
        }

        // 三条 pipe：stdin 主动关闭、stdout/stderr 并发读取。
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdoutCollector = StreamCollector()
        let stderrCollector = StreamCollector()

        // 退出与超时竞速：一次结果盒保证只有一个结果生效。
        let exitRace = ExitRace()
        process.terminationHandler = { finished in
            exitRace.resolve(.exited(finished.terminationStatus))
        }

        do {
            try process.run()
        } catch {
            // 启动失败：清理回调，报告可读错误，绝不崩溃。
            process.terminationHandler = nil
            throw ProcessRunnerError.launchFailed(error.localizedDescription)
        }

        // stdin 在后台队列写入并关闭：大块输入写满 pipe 时不会卡住等待退出。
        // capture stdinPipe 保证写入期间 pipe 不被释放。
        let stdinPayload = stdin
        DispatchQueue.global(qos: .utility).async {
            let handle = stdinPipe.fileHandleForWriting
            if let stdinPayload, !stdinPayload.isEmpty {
                do {
                    try handle.write(contentsOf: stdinPayload)
                } catch {
                    // 子进程提前退出导致 EPIPE：属正常现象，交由退出码判断。
                }
            }
            try? handle.close()
        }

        // 两条流的读取回调：availableData 为空表示 EOF；回调在 EOF 时自摘除。
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                stdoutCollector.finish()
            } else {
                stdoutCollector.append(chunk)
            }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                stderrCollector.finish()
            } else {
                stderrCollector.append(chunk)
            }
        }

        // 超时计时器：到期只 resolve 一次；正常退出后取消。
        var timeoutTask: Task<Void, Never>?
        if timeout > 0 {
            timeoutTask = Task {
                try? await Task.sleep(for: .seconds(timeout))
                guard !Task.isCancelled else { return }
                exitRace.resolve(.timedOut)
            }
        }

        let outcome = await withCheckedContinuation { continuation in
            exitRace.install(continuation)
        }
        timeoutTask?.cancel()

        if case .timedOut = outcome {
            // SIGTERM → 短暂等待 → SIGKILL；随后有界等待退出与流收尾，
            // 但绝不无限等待持有 pipe 的后代进程。
            await terminateTree(process)
            _ = await waitForExit(process, seconds: 2)
            await waitForCollectors(stdoutCollector, stderrCollector, seconds: 0.5)
            clearReadHandlers(stdoutPipe: stdoutPipe, stderrPipe: stderrPipe)
            throw ProcessRunnerError.timedOut
        }

        // 正常退出：等两条流读到 EOF（有界兜底），再快照数据。
        await waitForCollectors(stdoutCollector, stderrCollector, seconds: 2)
        clearReadHandlers(stdoutPipe: stdoutPipe, stderrPipe: stderrPipe)

        guard case .exited(let exitCode) = outcome else {
            // 理论上不可达（outcome 只有 exited/timedOut 两种）；按超时处理。
            throw ProcessRunnerError.timedOut
        }

        let stdoutData = stdoutCollector.data
        let stderrData = stderrCollector.data
        if exitCode != 0 {
            throw ProcessRunnerError.nonZeroExit(code: exitCode,
                                                 stderr: String(decoding: stderrData,
                                                                as: UTF8.self))
        }
        return ProcessResult(exitCode: exitCode, stdout: stdoutData, stderr: stderrData)
    }

    // MARK: - 私有实现

    /// 终止子进程：先 SIGTERM，短暂轮询不退出则 SIGKILL。
    /// 只用非阻塞的 isRunning 与短 sleep，避免在异步上下文阻塞线程。
    private func terminateTree(_ process: Process) async {
        if process.isRunning {
            process.terminate()
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(0.5))
        while process.isRunning && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        if process.isRunning {
            let pid = process.processIdentifier
            if pid > 0 {
                kill(pid, SIGKILL)
            }
        }
    }

    /// 有界等待子进程退出；返回是否已退出。
    private func waitForExit(_ process: Process, seconds: TimeInterval) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < deadline {
            if !process.isRunning { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return !process.isRunning
    }

    /// 有界等待两条流都读到 EOF（防止数据仍在内核缓冲时提前快照）。
    private func waitForCollectors(_ stdout: StreamCollector,
                                   _ stderr: StreamCollector,
                                   seconds: TimeInterval) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < deadline {
            if stdout.isFinished && stderr.isFinished { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// 摘除读回调；collector 已保存全部数据，之后不再追加。
    private func clearReadHandlers(stdoutPipe: Pipe, stderrPipe: Pipe) {
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
    }
}

// MARK: - 私有辅助类型

/// 线程安全的字节收集器：readabilityHandler 在任意队列 append，run 在异步上下文快照。
private final class StreamCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()
    private var finished = false

    /// 追加一段数据。
    func append(_ chunk: Data) {
        lock.lock()
        storage.append(chunk)
        lock.unlock()
    }

    /// 标记已读到 EOF。
    func finish() {
        lock.lock()
        finished = true
        lock.unlock()
    }

    /// 已收集数据的快照。
    var data: Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    /// 是否已读到 EOF。
    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }
}

/// 退出 / 超时竞速的结果。
private enum ExitOutcome: Sendable {
    /// 子进程已退出，携带退出码。
    case exited(Int32)
    /// 超过 timeout。
    case timedOut
}

/// 一次结果盒：terminationHandler 与超时计时器竞速，第一个结果生效，后到者被忽略。
/// 先 resolve 再 install（或反之）都不会丢失结果，也不会重复 resume。
private final class ExitRace: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: ExitOutcome?
    private var continuation: CheckedContinuation<ExitOutcome, Never>?

    /// 记录结果；已有结果时忽略。
    func resolve(_ value: ExitOutcome) {
        lock.lock()
        guard outcome == nil else {
            lock.unlock()
            return
        }
        outcome = value
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: value)
    }

    /// 安装等待续体；结果已就绪时立即恢复。
    func install(_ continuation: CheckedContinuation<ExitOutcome, Never>) {
        lock.lock()
        if let outcome {
            lock.unlock()
            continuation.resume(returning: outcome)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }
}
