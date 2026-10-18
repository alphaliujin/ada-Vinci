import Foundation
import Darwin
import AdaProtocol

public struct ExecOptions: Sendable {
    public var maxOutputBytes: Int
    public var readGrace: Duration
    public init(maxOutputBytes: Int = 16 << 20, readGrace: Duration = .seconds(1)) {
        self.maxOutputBytes = maxOutputBytes
        self.readGrace = readGrace
    }
}

public func registerExecTools(_ registry: inout ToolRegistry, options: ExecOptions) {
    registry.register(Tool(
        name: "exec",
        description: "执行命令（/bin/sh -c，流式输出）",
        schemaJSON: #"{"type":"object","required":["command"],"properties":{"command":{"type":"string"},"args":{"type":"array","items":{"type":"string"}},"cwd":{"type":"string"},"env":{"type":"object"},"timeoutMs":{"type":"integer"}}}"#
    ) { args, context in
        try await runExec(args, context: context, options: options)
    })
}

private func runExec(_ raw: Data, context: ToolContext, options: ExecOptions) async throws -> [String: Any] {
    guard let object = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
          let command = object["command"] as? String, !command.isEmpty else {
        throw RPCError(code: -32602, message: "command 必填")
    }
    let args = object["args"] as? [String] ?? []
    let cwd = object["cwd"] as? String
    let env = object["env"] as? [String: String] ?? [:]
    let timeoutMs = (object["timeoutMs"] as? NSNumber)?.int64Value ?? 0
    if timeoutMs < 0 { throw RPCError(code: -32602, message: "timeoutMs 非法") }

    let line = buildCommandLine(command, args: args)
    let spawned: SpawnedProcess
    do {
        spawned = try spawnShell(commandLine: line, cwd: cwd, env: env)
    } catch {
        throw RPCError(code: -32603, message: "启动失败: \(error)")
    }

    let budget = OutputBudget(limit: options.maxOutputBytes)
    let latch = CompletionLatch(2)
    let stdoutStream = PipeStream(handle: spawned.stdout, latch: latch)
    let stderrStream = PipeStream(handle: spawned.stderr, latch: latch)
    let stdoutTask = Task {
        for await chunk in stdoutStream.chunks {
            let n = await budget.take(chunk.count)
            if n > 0 { await context.notifications.notification(method: "ada/stdout", data: Data(chunk.prefix(n))) }
        }
    }
    let stderrTask = Task {
        for await chunk in stderrStream.chunks {
            let n = await budget.take(chunk.count)
            if n > 0 { await context.notifications.notification(method: "ada/stderr", data: Data(chunk.prefix(n))) }
        }
    }

    let reapState = ProcessReapState()
    let waitTask = Task.detached { reapState.waitAndReap(spawned.pid) }
    var timeoutTask: Task<Void, Never>?
    if timeoutMs > 0 {
        timeoutTask = Task {
            try? await Task.sleep(for: .milliseconds(timeoutMs))
            guard !Task.isCancelled else { return }
            reapState.killIfRunning(spawned.pid, reason: .timeout)
        }
    }
    let exitCode: Int32 = await withTaskCancellationHandler {
        await waitTask.value
    } onCancel: {
        reapState.killIfRunning(spawned.pid, reason: .cancelled)
    }
    timeoutTask?.cancel()
    await timeoutTask?.value

    if !(await latch.wait(timeout: options.readGrace)) {
        // 仍有进程（如后台孙进程）持有管道写端且未退出：主动收尾读端。
        // 注意 FileHandle.closeFile() 不会触发 readabilityHandler，
        // 必须显式 finish 流与 latch，否则读取任务会永远挂起。
        stdoutStream.finish()
        stderrStream.finish()
        spawned.stdout.closeFile()
        spawned.stderr.closeFile()
        _ = await latch.wait(timeout: options.readGrace)
    }
    _ = await stdoutTask.value
    _ = await stderrTask.value

    // 只有真正杀死了进程树才报告超时/取消；自然退出（已回收）保持原始结果。
    switch reapState.reason {
    case .timeout:
        throw RPCError(code: -32001, message: "exec 超时（\(timeoutMs) ms），进程树已终止")
    case .cancelled:
        throw RPCError(code: -32001, message: "exec 已取消，进程树已终止")
    case .none:
        break
    }
    return ["exitCode": Int(exitCode), "truncated": await budget.truncated]
}

/// 串行化「waitpid 回收」与「kill 进程组」：pid 一旦被回收就可能被系统复用，
/// 回收后再 `kill(-pid, SIGKILL)` 会误杀无关进程组。判定与 kill 都在同一把锁内。
final class ProcessReapState: @unchecked Sendable {
    enum Termination: Equatable {
        case none
        case timeout
        case cancelled
    }

    private let lock = NSLock()
    private var reaped = false
    private var termination: Termination = .none

    /// 唯一的阻塞 waitpid 回收点；返回退出码（信号终止时为负的信号值）。
    func waitAndReap(_ pid: pid_t) -> Int32 {
        let code = waitExitCode(pid)
        lock.lock()
        reaped = true
        lock.unlock()
        return code
    }

    /// 仅当进程尚未被回收时杀整个进程组，并记录终止原因。
    /// 返回 true 表示本次调用赢得竞态（真的发出了 kill）。
    @discardableResult
    func killIfRunning(_ pid: pid_t, reason: Termination) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !reaped, termination == .none else { return false }
        killTree(pid)
        termination = reason
        return true
    }

    /// 与 `killIfRunning` 在同一把锁下读取，确保看到已记录的终止原因。
    var reason: Termination {
        lock.lock()
        defer { lock.unlock() }
        return termination
    }
}

/// 把管道读端转成 AsyncStream：EOF（availableData 为空）时收尾；
/// 也可由调用方在宽限期超时后显式 `finish()`，保证读取任务一定能结束。
private final class PipeStream: @unchecked Sendable {
    let chunks: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let handle: FileHandle
    private let latch: CompletionLatch
    private let lock = NSLock()
    private var finished = false

    init(handle: FileHandle, latch: CompletionLatch) {
        self.handle = handle
        self.latch = latch
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        self.chunks = stream
        self.continuation = continuation
        handle.readabilityHandler = { [weak self] h in
            guard let self else { return }
            let data = h.availableData
            if data.isEmpty {
                self.finish()
            } else {
                self.continuation.yield(data)
            }
        }
    }

    func finish() {
        lock.lock()
        let alreadyFinished = finished
        finished = true
        lock.unlock()
        guard !alreadyFinished else { return }
        handle.readabilityHandler = nil
        continuation.finish()
        Task { await latch.done() }
    }
}

public final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    public init() {}
    public func set() { lock.lock(); value = true; lock.unlock() }
    public var get: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

public actor CompletionLatch {
    private var remaining: Int
    private var waiter: CheckedContinuation<Bool, Never>?
    public init(_ count: Int) { remaining = count }
    public func done() {
        remaining -= 1
        if remaining == 0 { waiter?.resume(returning: true); waiter = nil }
    }
    public func wait(timeout: Duration) async -> Bool {
        if remaining == 0 { return true }
        return await withCheckedContinuation { cont in
            waiter = cont
            Task { try? await Task.sleep(for: timeout); await self.timeout() }
        }
    }
    private func timeout() { waiter?.resume(returning: false); waiter = nil }
}
