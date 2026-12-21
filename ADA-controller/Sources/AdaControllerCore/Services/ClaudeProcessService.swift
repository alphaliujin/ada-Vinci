// ClaudeProcessService.swift
// 一个活跃会话的 claude CLI 子进程服务：启动、事件泵、控制通道、权限撤回与终止
//（设计文档 §6.5 的生命周期、stdin/stdout/stderr 与结束会话语义）。
//
// 职责：
// - 每个实例对应一个 claude 子进程（同一时刻最多一个活跃会话）；
// - start：构造 Process + 三条 Pipe，注册 terminationHandler，运行，
//   随后把 stdout/stderr 的 readabilityHandler 接入各自 AsyncStream，
//   由独立的 pump 任务做行切分（LineSplitter）；
// - stdout 每行交给 ClaudeStreamDecoder：
//   * .event → 发 .item 事件；system/init 与 result 携带的 session_id 去重后
//     额外发 .sessionID；
//   * permissionRequest → 记录 request_id 并 spawn 任务交给 ControlChannel
//     （询问用户并回写 control_response），ask 返回后移除记录；
//   * controlRequest/controlResponse/controlCancelRequest → 交给 ControlChannel；
// - stderr 每行发 .stderrLine（独立泵，写满 2MB 也不会阻塞 stdout）；
// - terminationHandler：恰好一次地把状态置为 .stopped(exitCode:)，发事件，
//   并对仍在等待的权限请求调用 prompting.cancel（fail closed）；
// - stdout 先于 termination 到达 EOF：等 termination 0.2 秒，仍无回调则以
//   .stopped(exitCode: nil) 收尾（同样恰好一次）；
// - stop：关闭 stdin → 最多等 5 秒 → SIGTERM → 等 1 秒 → SIGKILL；
//   全程非阻塞轮询（Task.sleep），保证一定返回。
//
// 并发语义：
// - 全部可变状态由 actor 串行化；等待期间 actor 可重入（例如 stop 轮询时
//   termination 回调可以完成收尾）；
// - 读写回调、pump 任务都用弱引用 self，且带「会话代际」校验：重开新会话后
//   迟到的旧回调不会污染新会话的状态或事件流；
// - 所有事件都通过调用方提供的 @Sendable 闭包同步发出，服务内部不持有 UI；
// - 没有 try! / as!；写 stdin 失败（子进程已退出）静默忽略。

import Darwin
import Foundation

/// 启动一个 claude 子进程所需的全部参数（值语义，可比较）。
public struct LaunchSpec: Equatable, Sendable {
    /// claude 可执行文件（作为进程可执行文件，不出现在参数数组里）。
    public var executable: URL
    /// 完整启动参数（由 ClaudeArgumentsBuilder 生成）。
    public var arguments: [String]
    /// 子进程环境变量（已由调用方按 §6.5 清理/叠加，本类型不再处理）。
    public var environment: [String: String]
    /// 会话工作目录。
    public var currentDirectory: URL

    /// 逐字段构造。
    public init(executable: URL,
                arguments: [String],
                environment: [String: String],
                currentDirectory: URL) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.currentDirectory = currentDirectory
    }
}

/// Claude 子进程的生命周期状态。
public enum ClaudeProcessState: Equatable, Sendable {
    /// 尚未启动。
    case idle
    /// 正在启动（已发出 starting、尚未确认运行）。
    case starting
    /// 正在运行，可接收 send / interrupt 等输入。
    case running
    /// 已退出；exitCode 未知时为 nil。
    case stopped(exitCode: Int32?)
    /// 启动失败或运行前失败；String 为可展示的错误文案。
    case failed(String)
}

/// Claude 进程服务向调用方发出的事件。
public enum ClaudeProcessEvent: Equatable, Sendable {
    /// 生命周期状态变化（starting / running / stopped / failed）。
    case stateChanged(ClaudeProcessState)
    /// stdout 解码出的业务 / 控制项（业务事件统一以 .item(.event(...)) 送达）。
    case item(ClaudeStreamItem)
    /// stderr 的一行文本（UTF-8 容错解码）。
    case stderrLine(String)
    /// CLI 会话 id（init 或 result 事件携带；重复 id 去重）。
    case sessionID(String)
    /// 当前模型变化（Hermes ACP 握手/切换模型后发出；Claude 服务不发送）。
    case modelChanged(String?)
}

/// 单个会话的 claude 子进程服务（actor）。
public actor ClaudeProcessService {

    // MARK: - 依赖与配置

    /// 权限询问实现（生产为 PermissionCoordinator，测试注入桩）。
    private let prompting: any PermissionPrompting
    /// App 主动控制请求等待 CLI 回执的秒数（interrupt / set_model / set_permission_mode）。
    private let requestTimeout: TimeInterval
    /// 无状态的 stream-json 行解码器。
    private let decoder = ClaudeStreamDecoder()

    // MARK: - 传输资源

    /// 当前（或最近一次）子进程。
    private var process: Process?
    /// 三条 pipe 的引用；在 teardown 时释放（Pipe 释放即关闭文件描述符）。
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    /// 串行写 stdin 的 actor，保证并发写不会交错。
    private var stdinWriter: StdinWriter?
    /// stdio 控制通道（权限/控制请求）。
    private var channel: ControlChannel?
    /// 调用方的事件接收闭包；start 时设置，stop/termination 后仍保留（供迟到的收尾事件）。
    private var eventSink: (@Sendable (ClaudeProcessEvent) -> Void)?

    // MARK: - 事件流与权限记账

    /// stdout / stderr 的 AsyncStream 续体；EOF 或清理时 finish。
    private var stdoutContinuation: AsyncStream<Data>.Continuation?
    private var stderrContinuation: AsyncStream<Data>.Continuation?
    /// 消费流的 pump 任务；teardown 时取消。
    private var pumpTasks: [Task<Void, Never>] = []
    /// 本次会话应完成的 pump 数（stdout/stderr）与已完成数。
    /// stop 在拆传输前有界等待它排空，避免丢掉管道中尚未消费的末尾事件。
    private var expectedPumpCount = 0
    private var finishedPumpCount = 0
    /// 仍在询问用户、尚未回执的权限请求 id（termination 时全部撤回）。
    private var pendingPermissionIDs: Set<String> = []
    /// 权限请求 id → 处理任务，供记账与去重。
    private var permissionTasks: [String: Task<Void, Never>] = [:]

    // MARK: - 状态

    /// 生命周期状态（对外只读）。
    private var currentState: ClaudeProcessState = .idle
    /// 会话代际：每次 start 递增，旧会话迟到的回调据此丢弃。
    private var sessionGeneration = 0
    /// .stopped 是否已发出（保证恰好一次）。
    private var stoppedEmitted = false
    /// stop() 在途：阻止同一代际的 start 在 stop 等待期间继续把进程拉起来。
    private var stopRequested = false
    /// 最近一次发出的 session id（init 与 result 重复时不重复上报）。
    private var lastSessionID: String?

    /// 创建服务。
    ///
    /// - Parameters:
    ///   - prompting: 权限询问实现。
    ///   - interruptTimeout: 控制请求等待回执的秒数，默认 5（设计文档 §6.7）。
    public init(prompting: any PermissionPrompting, interruptTimeout: TimeInterval = 5) {
        self.prompting = prompting
        self.requestTimeout = interruptTimeout
    }

    /// 当前生命周期状态。
    public var state: ClaudeProcessState { currentState }

    // MARK: - 启动

    /// 启动子进程并把事件推送给 onEvent。
    ///
    /// 已在 starting/running 时拒绝：向本次调用方发出
    /// `.stateChanged(.failed("进程已在运行"))` 并返回，不影响原进程。
    @discardableResult
    public func start(_ spec: LaunchSpec,
                      onEvent: @escaping @Sendable (ClaudeProcessEvent) -> Void) async -> Int? {
        // 1. 双重启动保护：先发失败事件（不改内部状态），直接返回。
        if currentState == .starting || currentState == .running {
            onEvent(.stateChanged(.failed("进程已在运行")))
            return nil
        }

        // 2. 立即占用状态（在第一个 await 之前），避免并发 start 穿插。
        sessionGeneration += 1
        let generation = sessionGeneration
        stopRequested = false
        eventSink = onEvent
        stoppedEmitted = false
        lastSessionID = nil
        currentState = .starting
        onEvent(.stateChanged(.starting))

        // 3. 撤回上一段会话可能遗留的未决权限（正常 stop 后应为空），再清理资源。
        let stalePermissionIDs = Array(pendingPermissionIDs)
        pendingPermissionIDs.removeAll()
        for requestID in stalePermissionIDs {
            await prompting.cancel(requestID)
        }
        await teardownTransport(generation: generation)
        // stop() 可能在上面几个 await 期间进来（进程尚未启动）：此时放弃本轮，
        // 避免 stop 返回后仍把 claude 拉起来。
        if stopRequested {
            await finishStopped(exitCode: nil, generation: generation)
            return nil
        }

        // 4. 构造进程与三条 pipe。
        let process = Process()
        process.executableURL = spec.executable
        process.arguments = spec.arguments
        process.environment = spec.environment
        process.currentDirectoryURL = spec.currentDirectory

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        // 控制通道：所有写出经 StdinWriter 串行落到 stdin。
        let writer = StdinWriter(handle: stdinPipe.fileHandleForWriting)
        let channel = ControlChannel(write: { data in await writer.write(data) },
                                     requestTimeout: requestTimeout,
                                     prompter: prompting)

        self.process = process
        self.stdinPipe = stdinPipe
        self.stdoutPipe = stdoutPipe
        self.stderrPipe = stderrPipe
        self.stdinWriter = writer
        self.channel = channel

        // 5. stdout / stderr 各自一条流：readabilityHandler 只负责搬运字节，
        //    行切分与事件发布在各自的 pump 任务里做（stderr 再大也不阻塞 stdout）。
        let (stdoutStream, stdoutContinuation) = AsyncStream<Data>.makeStream()
        let (stderrStream, stderrContinuation) = AsyncStream<Data>.makeStream()
        self.stdoutContinuation = stdoutContinuation
        self.stderrContinuation = stderrContinuation

        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                stdoutContinuation.finish()
            } else {
                stdoutContinuation.yield(chunk)
            }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                stderrContinuation.finish()
            } else {
                stderrContinuation.yield(chunk)
            }
        }

        // 6. 退出回调：弱引用 self + 会话代际，避免旧进程污染新会话。
        process.terminationHandler = { [weak self] finished in
            let exitCode = finished.terminationStatus
            Task { await self?.handleTermination(exitCode: exitCode, generation: generation) }
        }

        // 7. 启动；失败时清理并发出 failed（绝不崩溃）。
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            let message = "进程启动失败：\(error.localizedDescription)"
            await teardownTransport(generation: generation)
            currentState = .failed(message)
            onEvent(.stateChanged(.failed(message)))
            return nil
        }

        currentState = .running
        onEvent(.stateChanged(.running))

        // 8. pump：行为与顺序由单一任务保证（stdout 行按到达顺序逐条处理）。
        expectedPumpCount = 2
        finishedPumpCount = 0
        let stdoutPump = Task { [weak self] in
            var splitter = LineSplitter()
            for await chunk in stdoutStream {
                for line in splitter.append(chunk) {
                    await self?.handleStdoutLine(line, generation: generation)
                }
                if splitter.overflowed { break }
            }
            if splitter.overflowed {
                await self?.failForOversizedLine(stream: "stdout", generation: generation)
            } else {
                await self?.handleStdoutEOF(generation: generation)
            }
            await self?.pumpFinished(generation: generation)
        }
        let stderrPump = Task { [weak self] in
            var splitter = LineSplitter()
            for await chunk in stderrStream {
                for line in splitter.append(chunk) {
                    await self?.emitStderrLine(line, generation: generation)
                }
                if splitter.overflowed { break }
            }
            if splitter.overflowed {
                await self?.failForOversizedLine(stream: "stderr", generation: generation)
            }
            await self?.pumpFinished(generation: generation)
        }
        pumpTasks = [stdoutPump, stderrPump]
        return generation
    }

    // MARK: - 输入

    /// 发送一条用户轮次（仅 running 时有效；其它状态是安全空操作）。
    public func send(text: String, focusMachine: String?) async {
        guard currentState == .running, let writer = stdinWriter else { return }
        // UserTurnEncoder 已保证结尾换行；编码失败静默放弃（对象只含 JSON 值）。
        guard let line = try? UserTurnEncoder.line(text: text, focusMachine: focusMachine) else {
            return
        }
        await writer.write(line)
    }

    /// 中断当前轮次（不杀进程）；仅 running 时转发给控制通道。
    /// - Returns: CLI 是否回执成功；非 running、超时或回执非 success 时为 false。
    @discardableResult
    public func interrupt() async -> Bool {
        guard currentState == .running, let channel else { return false }
        return await channel.interrupt()
    }

    /// 会话内切换模型；仅 running 时转发给控制通道。
    /// - Returns: CLI 是否回执成功；非 running、超时或回执非 success 时为 false。
    @discardableResult
    public func setModel(_ model: String) async -> Bool {
        guard currentState == .running, let channel else { return false }
        return await channel.setModel(model)
    }

    /// 会话内切换权限模式；仅 running 时转发给控制通道。
    /// - Returns: CLI 是否回执成功；非 running、超时或回执非 success 时为 false。
    @discardableResult
    public func setPermissionMode(_ mode: PermissionMode) async -> Bool {
        guard currentState == .running, let channel else { return false }
        return await channel.setPermissionMode(mode)
    }

    // MARK: - 停止

    /// 结束会话：关闭 stdin → 等 5 秒 → SIGTERM → 等 1 秒 → SIGKILL。
    ///
    /// 所有等待都是有界轮询（50ms 间隔），保证必定返回；最终状态一定是
    /// `.stopped`（退出码未知时为 nil）。未启动过时是安全空操作。
    /// - Parameter expectedSession: 传入 start 返回的会话令牌时，只有该会话仍是
    ///   当前会话才停止；旧 begin 的迟到收尾不会误停新会话。
    public func stop(expectedSession: Int? = nil) async {
        if let expectedSession, expectedSession != sessionGeneration { return }
        stopRequested = true
        guard let process else { return }
        let generation = sessionGeneration

        // 1. 关闭 stdin：CLI 会跑完当前轮次后自然退出（设计文档 §6.5）。
        let writer = stdinWriter
        stdinWriter = nil
        if let writer {
            await writer.close()
        }
        if await pollUntilExited(process, seconds: 5) {
            await waitForPumpsToDrain(generation: generation)
            await finishStopped(exitCode: safeExitCode(of: process), generation: generation)
            await teardownTransport(generation: generation)
            return
        }

        // 2. SIGTERM，再等 1 秒。
        if process.isRunning {
            process.terminate()
        }
        if await pollUntilExited(process, seconds: 1) {
            await waitForPumpsToDrain(generation: generation)
            await finishStopped(exitCode: safeExitCode(of: process), generation: generation)
            await teardownTransport(generation: generation)
            return
        }

        // 3. SIGKILL 兜底；之后无论是否确认退出都以 stopped 收尾，绝不挂起。
        let pid = process.processIdentifier
        if pid > 0 {
            kill(pid, SIGKILL)
        }
        _ = await pollUntilExited(process, seconds: 1)
        await waitForPumpsToDrain(generation: generation)
        await finishStopped(exitCode: safeExitCode(of: process), generation: generation)
        await teardownTransport(generation: generation)
    }

    // MARK: - stdout 处理

    /// 处理一行 stdout：解码并按类型分发（事件上报 / 控制通道 / 权限任务）。
    private func handleStdoutLine(_ line: Data, generation: Int) async {
        guard generation == sessionGeneration else { return }
        let items = decoder.decode(line)
        for item in items {
            switch item {
            case .event(let event):
                // init 与 result 都可能携带 session_id；去重后单独上报。
                if case .system(let subtype, let sessionID) = event,
                   subtype == "init",
                   let identifier = sessionID {
                    emitSessionID(identifier, generation: generation)
                }
                if case .result(_, _, _, _, let sessionID) = event,
                   let identifier = sessionID {
                    emitSessionID(identifier, generation: generation)
                }
                emit(.item(item))
            case .permissionRequest(let requestID, _):
                // 记录未决 id（termination 时据此撤回），并 spawn 独立任务处理询问：
                // ask 可能等待用户很久，不能阻塞 stdout 泵与其它控制请求。
                pendingPermissionIDs.insert(requestID)
                let task = Task { [weak self] in
                    await self?.routeToChannel(item, generation: generation)
                    await self?.permissionResolved(requestID, generation: generation)
                }
                permissionTasks[requestID] = task
            case .controlRequest, .controlResponse, .controlCancelRequest:
                // 非权限控制项由控制通道即时应答 / 匹配回执，开销很小。
                await routeToChannel(item, generation: generation)
            case .unknown, .invalid:
                // 未知 / 非法输入不产生输出（fail closed）。
                break
            }
        }
    }

    /// stdout 流 EOF：先等 termination 回调；0.2 秒内没有则以未知退出码收尾。
    /// 与 terminationHandler 共用 stoppedEmitted 守卫，保证 .stopped 恰好一次。
    ///
    /// 代际隔离：旧会话迟到的 EOF 回调直接静默返回，绝不调用 cleanupStreams()。
    /// start() 已通过 teardownTransport() 清理旧资源；此时 actor 上的
    /// stdoutPipe/stderrPipe/continuations/pumpTasks 属于新会话，若在这里清理
    /// 会把新会话的传输整个拆掉（review finding 1）。
    private func handleStdoutEOF(generation: Int) async {
        guard generation == sessionGeneration else { return }
        guard !stoppedEmitted, currentState == .running else {
            cleanupStreams()
            return
        }
        // 给 terminationHandler 一个抢先的机会（正常进程退出总会有回调）。
        try? await Task.sleep(for: .milliseconds(200))
        if Task.isCancelled { return }
        // 睡眠期间可能发生了重启：过期代际同样只返回，不触碰新会话资源。
        guard generation == sessionGeneration else { return }
        guard !stoppedEmitted else {
            cleanupStreams()
            return
        }
        await finishStopped(exitCode: nil, generation: generation)
        // finishStopped 内部会 await 权限撤回；期间可能已有新 start，
        // 此时不能再清理属于新会话的流。
        guard generation == sessionGeneration else { return }
        cleanupStreams()
    }

    /// 标记一条 pump 已消费完流（或已因超限/取消退出）。
    private func pumpFinished(generation: Int) {
        guard generation == sessionGeneration else { return }
        finishedPumpCount += 1
    }

    /// 有界等待 stdout/stderr pump 排空：进程退出时管道里可能还有最后一轮
    /// assistant/result 行。超时后由 teardown 取消，绝不无限挂起。
    private func waitForPumpsToDrain(generation: Int,
                                     timeout: Duration = .seconds(1)) async {
        guard generation == sessionGeneration else { return }
        let expected = expectedPumpCount
        guard expected > 0 else { return }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while finishedPumpCount < expected, ContinuousClock.now < deadline {
            if Task.isCancelled { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// 流中出现超过 NDJSONLimits.maxLineBytes 的单行：协议已不可恢复。
    /// 以 failed 收尾并终止进程，避免拖着无法解析的会话继续运行。
    private func failForOversizedLine(stream: String, generation: Int) async {
        guard generation == sessionGeneration, currentState == .running else { return }
        // 直接进入终态 failed，不再补发 stopped（进程尚未自然退出）。
        stoppedEmitted = true
        let message = "CLI \(stream) 单行超过 "
            + "\(NDJSONLimits.maxLineBytes / (1 << 20)) MiB，已终止会话"
        currentState = .failed(message)
        emit(.stateChanged(.failed(message)))

        let pendingIDs = Array(pendingPermissionIDs)
        pendingPermissionIDs.removeAll()
        permissionTasks.removeAll()
        let writer = stdinWriter
        stdinWriter = nil
        for requestID in pendingIDs {
            await prompting.cancel(requestID)
        }

        if let process, process.isRunning {
            process.terminate()
            let exited = await pollUntilExited(process, seconds: 1)
            if !exited, process.isRunning, process.processIdentifier > 0 {
                kill(process.processIdentifier, SIGKILL)
                _ = await pollUntilExited(process, seconds: 1)
            }
        }
        if let writer {
            await writer.close()
        }
        await teardownTransport(generation: generation)
    }

    /// stderr 一行：UTF-8 容错解码后上报。
    private func emitStderrLine(_ line: Data, generation: Int) {
        guard generation == sessionGeneration else { return }
        emit(.stderrLine(String(decoding: line, as: UTF8.self)))
    }

    /// session id 去重上报：与上次相同的 id 不重复发送。
    private func emitSessionID(_ identifier: String, generation: Int) {
        guard generation == sessionGeneration else { return }
        guard identifier != lastSessionID else { return }
        lastSessionID = identifier
        emit(.sessionID(identifier))
    }

    /// 把控制项交给 ControlChannel；控制通道不存在（已清理）时静默跳过。
    private func routeToChannel(_ item: ClaudeStreamItem, generation: Int) async {
        guard generation == sessionGeneration else { return }
        guard let channel else { return }
        await channel.handle(item)
    }

    /// 权限询问结束（allow/deny/撤回）：移除未决记账。
    private func permissionResolved(_ requestID: String, generation: Int) {
        guard generation == sessionGeneration else { return }
        pendingPermissionIDs.remove(requestID)
        permissionTasks.removeValue(forKey: requestID)
    }

    // MARK: - 终止与清理

    /// terminationHandler 回调：转入统一收尾。
    private func handleTermination(exitCode: Int32, generation: Int) async {
        await finishStopped(exitCode: exitCode, generation: generation)
    }

    /// 恰好一次地把会话收尾为 .stopped：
    /// 置状态并发事件、摘除 termination 回调、以 cancel 撤回全部未决权限（fail
    /// closed）、关闭 stdin。stdout/stderr 的读回调由 EOF 路径或 stop 的 teardown
    /// 摘除（先让 pump 把已写入管道的数据消费完，避免丢失最后一轮事件）。
    private func finishStopped(exitCode: Int32?, generation: Int) async {
        guard generation == sessionGeneration else { return }
        guard !stoppedEmitted else { return }
        stoppedEmitted = true
        currentState = .stopped(exitCode: exitCode)
        emit(.stateChanged(.stopped(exitCode: exitCode)))
        process?.terminationHandler = nil

        let pendingIDs = Array(pendingPermissionIDs)
        pendingPermissionIDs.removeAll()
        permissionTasks.removeAll()
        // 先同步摘下当前 writer，再 await 权限撤回：期间若已有新 start，
        // 关闭的仍是旧 writer，不会误关新会话的 stdin。
        let writer = stdinWriter
        stdinWriter = nil
        for requestID in pendingIDs {
            await prompting.cancel(requestID)
        }

        if let writer {
            await writer.close()
        }
    }

    /// 摘除流回调并结束流：pump 消费完缓冲后自然退出（同时取消以立即释放）。
    private func cleanupStreams() {
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        stdoutContinuation?.finish()
        stderrContinuation?.finish()
        stdoutContinuation = nil
        stderrContinuation = nil
        for task in pumpTasks {
            task.cancel()
        }
        pumpTasks.removeAll()
    }

    /// 释放全部传输资源（进程、pipe、控制通道、流、权限任务）；
    /// 关停 stdin 后由 Pipe 释放负责最终关闭文件描述符。
    /// - Parameter generation: 传入时仅在仍是当前代际才清理，避免旧 stop 的
    ///   迟到收尾拆掉新会话的传输。
    private func teardownTransport(generation: Int? = nil) async {
        if let generation, generation != sessionGeneration { return }
        cleanupStreams()
        process?.terminationHandler = nil
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        stderrPipe = nil
        stdoutContinuation = nil
        stderrContinuation = nil
        stdinWriter = nil
        channel = nil
        pendingPermissionIDs.removeAll()
        permissionTasks.removeAll()
    }

    /// 有界轮询等待进程退出；返回是否已退出。50ms 间隔，保证不忙等。
    private func pollUntilExited(_ process: Process, seconds: TimeInterval) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < deadline {
            if !process.isRunning { return true }
            if Task.isCancelled { return !process.isRunning }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return !process.isRunning
    }

    /// 读取退出码：仅在进程确实已退出时访问 terminationStatus（运行中访问不安全）。
    private func safeExitCode(of process: Process) -> Int32? {
        process.isRunning ? nil : process.terminationStatus
    }

    /// 发出一个事件（事件闭包由调用方提供，必须支持任意线程/actor 语义）。
    private func emit(_ event: ClaudeProcessEvent) {
        eventSink?(event)
    }
}

// MARK: - stdin 串行写入

/// 串行写 stdin 的小 actor：并发调用经 actor 串行化，保证不会交错写同一行。
/// 子进程已退出时写入失败，标记关闭并静默忽略（调用方无需关心）。
private actor StdinWriter {
    private let handle: FileHandle
    private var closed = false

    init(handle: FileHandle) {
        self.handle = handle
    }

    /// 写出一整块数据（通常是一行 NDJSON）；已关闭或写入失败时安静放弃。
    func write(_ data: Data) {
        guard !closed else { return }
        do {
            try handle.write(contentsOf: data)
        } catch {
            // EPIPE 等：子进程已退出，后续写入不再尝试。
            closed = true
        }
    }

    /// 关闭写端（幂等）。
    func close() {
        guard !closed else { return }
        closed = true
        try? handle.close()
    }
}
