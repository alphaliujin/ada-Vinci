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
        schemaJSON: #"{"type":"object","required":["command"],"properties":{"command":{"type":"string"},"args":{"type":"array","items":{"type":"string"}},"cwd":{"type":"string"},"env":{"type":"object"},"timeoutMs":{"type":"integer"},"encoding":{"type":"string","enum":["gbk","utf8"],"description":"仅 Windows agent 使用"}}}"#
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
    var cwd = object["cwd"] as? String
    if let requested = cwd, !requested.isEmpty {
        // Go 对齐：cwd 必须在 spawn 前校验为已存在的目录，否则 -32602
        //（而非 -32603 的启动失败）。
        var st = stat()
        guard stat(requested, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            throw RPCError(code: -32602, message: "cwd 不存在或非目录: \(requested)")
        }
    } else if cwd?.isEmpty == true {
        cwd = nil // Go：空串等同未设置（cmd.Dir="" 即当前目录）
    }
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
    // 转发任务的完成计数：下面必须有界等待它们，不能直接 task.value——
    // 对端停读耗尽窗口时，notification 会永久挂在 reserveCredit 上，
    // 整个串行 exec worker 将再也无法返回。
    let forwarding = CompletionLatch(2)
    let stdoutTask = Task {
        for await chunk in stdoutStream.chunks {
            let n = await budget.take(chunk.count)
            if n > 0 { await context.notifications.notification(method: "ada/stdout", data: Data(chunk.prefix(n))) }
        }
        await forwarding.done()
    }
    let stderrTask = Task {
        for await chunk in stderrStream.chunks {
            let n = await budget.take(chunk.count)
            if n > 0 { await context.notifications.notification(method: "ada/stderr", data: Data(chunk.prefix(n))) }
        }
        await forwarding.done()
    }

    let reapState = ProcessReapState()
    // 阻塞的 waitpid 不得占用 Swift 协作线程池（并发 exec 下会钉死 worker）：
    // 放到独立 DispatchQueue 上执行，经 checked continuation 桥回；
    // 超时/取消语义（killIfRunning + reason 判定）完全不变。
    let waitQueue = DispatchQueue(label: "ada.exec.waitpid.\(spawned.pid)")
    var timeoutTask: Task<Void, Never>?
    if timeoutMs > 0 {
        timeoutTask = Task {
            try? await Task.sleep(for: .milliseconds(timeoutMs))
            guard !Task.isCancelled else { return }
            reapState.killIfRunning(spawned.pid, reason: .timeout)
        }
    }
    let exitCode: Int32 = await withTaskCancellationHandler {
        await withCheckedContinuation { (cont: CheckedContinuation<Int32, Never>) in
            waitQueue.async { cont.resume(returning: reapState.waitAndReap(spawned.pid)) }
        }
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
    // 进程回收后尚有输出未转发完：给一个宽限期。超时说明对端停读、
    // 发送窗口耗尽（reserveCredit 挂起），按 Go 的 abort 语义半关闭
    // 通道唤醒 credit 等待者，避免 exec worker 永久挂起。
    if await forwarding.wait(timeout: options.readGrace) {
        _ = await stdoutTask.value
        _ = await stderrTask.value
    } else {
        await context.channel.close(reason: .protocolViolation)
        if await forwarding.wait(timeout: options.readGrace) {
            _ = await stdoutTask.value
            _ = await stderrTask.value
        } else {
            // 通道已半关闭仍不收敛：放弃等待，任务随流结束自行退出。
            stdoutTask.cancel()
            stderrTask.cancel()
        }
    }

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
    private var waiter: (id: UUID, cont: CheckedContinuation<Bool, Never>)?
    public init(_ count: Int) { remaining = count }
    public func done() {
        remaining -= 1
        if remaining == 0, let current = waiter {
            waiter = nil
            current.cont.resume(returning: true)
        }
    }
    public func wait(timeout: Duration) async -> Bool {
        if remaining == 0 { return true }
        let id = UUID()
        return await withCheckedContinuation { cont in
            waiter = (id, cont)
            // 每次等待独立计时；旧等待的定时器不得误唤醒后续等待者。
            Task { try? await Task.sleep(for: timeout); await self.timeout(id: id) }
        }
    }
    private func timeout(id: UUID) {
        guard let current = waiter, current.id == id else { return }
        waiter = nil
        current.cont.resume(returning: false)
    }
}
