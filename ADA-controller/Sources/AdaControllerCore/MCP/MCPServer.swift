import Foundation

/// 面向 AI 工具的本地 MCP server（NDJSON over 注入的读写闭包）。
/// 对 AI 工具是 MCP server；每个 tools/call 剥离 `machine` 后经 MachineRouting
/// 路由到对应机器的 exec 通道。initialize/tools/list 为静态应答，与 ping、
/// 未知方法一样由读循环内联处理，从不进入待办队列；只有通过参数校验的
/// tools/call 进入队列并计入 64 上限。tools/call 跨机器并行（每连接最多
/// `maxConcurrentToolCalls` 个在途，同机请求由调度器排队、MachineSession
/// gate 兜底串行）。取消通知始终即时处理，ping 不受慢调用与待办上限影响；
/// 响应写回被背压时读循环自然停止（无增长队列，内核缓冲背压兜底）。
public actor MCPServer {
    /// 每连接允许同时在途的 tools/call 数（跨机器并行度上限）。
    private let maxConcurrentToolCalls = 4
    /// 待办上限：排队中 + 在途的 tools/call 达到该值即回 -32603 拒绝；
    /// 早取消表同上限（满时丢最旧）。
    private let maxPendingRequests = 64

    private let router: MachineRouting
    private let write: @Sendable (Data) async throws -> Void
    /// 解析会话允许操作的机器别名（完整标识/主机名/IP → 规范标识）；
    /// nil 表示不做额外限制（仅嵌入/测试场景），空候选拒绝全部远端调用。
    /// helper 始终以会话绑定列表构造。
    private let machineResolver: MachineResolver?
    private var inFlight: [String: Task<Void, Never>] = [:]
    private var requestMachines: [String: String] = [:]
    /// 每次 tools/call 的调用身份：取消只作用于本客户端自己的这次调用。
    private var requestTokens: [String: UUID] = [:]
    /// 取消通知可能先于对应 tools/call 被处理（读循环与 worker 并发）：
    /// 先记下请求 id，等该请求真正开始执行时直接放弃，不执行、不应答。
    /// FIFO 有界：早取消只是优化，丢失后该请求会执行完再回包，语义可接受。
    private var earlyCancellations: [String] = []
    private var waiter: CheckedContinuation<Void, Never>?
    /// 读循环已结束（EOF/读错误）：worker 处理完剩余请求后必须退出，
    /// 不能再等待永远不会被 resume 的 continuation。
    private var readerFinished = false
    /// 读循环生产、worker 消费的待办队列（actor 隔离，无需额外锁）。
    /// 只含通过参数校验的 tools/call；直答类请求内联处理，从不入队。
    private var requests: [ToolCallRequest] = []
    /// 已派发（占用并发槽）的 tools/call 数；完成回调递减并唤醒 worker。
    private var inFlightCalls = 0
    /// 每台机器已派发的调用数：同机请求在队列中等待，不占并发槽空等
    /// MachineSession gate，慢机器不会饿死其他机器的并行机会。
    private var activePerMachine: [String: Int] = [:]
    /// 进度通知串行发送：onOutput 是同步回调（来自会话读循环，不在本 actor），
    /// 经有界 AsyncStream 汇聚到单一发送任务，避免逐 chunk Task 与并发写交错。
    private var progressContinuation: AsyncStream<[String: Any]>.Continuation?

    public init(router: MachineRouting,
                allowedMachines: Set<String>? = nil,
                machineAliases: [String: [String]] = [:],
                write: @escaping @Sendable (Data) async throws -> Void) {
        self.router = router
        self.machineResolver = allowedMachines.map {
            MachineResolver(candidates: $0.sorted(), additionalAliases: machineAliases)
        }
        self.write = write
    }

    public func run(readLine: @escaping @Sendable () async throws -> Data?) async {
        requests.removeAll()
        let (progressStream, progressContinuation) = AsyncStream<[String: Any]>.makeStream(
            of: [String: Any].self, bufferingPolicy: .bufferingNewest(maxPendingRequests))
        self.progressContinuation = progressContinuation
        let progressSender = Task {
            for await payload in progressStream { await self.sendPayload(payload) }
        }
        // 单 worker 保持：负责取件与派发（不再 await task.value），
        // 使长 tools/call 期间读循环与队列消费都保持推进。
        let worker = Task {
            while let call = await self.nextDispatchable() {
                await self.execute(call)
            }
        }
        while true {
            let line: Data?
            do { line = try await readLine() } catch { break }
            guard let line else { break }
            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  object["jsonrpc"] as? String == "2.0",
                  let method = object["method"] as? String else {
                await sendError(id: NSNull(), code: -32700, message: "解析失败")
                continue
            }
            let req = RPCRequest(id: object["id"], method: method,
                                 params: object["params"] as? [String: Any])
            if req.isNotification {
                await handleNotification(req)
                continue
            }
            if req.method == "tools/call" {
                // 准入：校验参数并剥离 machine；非法者内联回 -32602、
                // 早取消者静默放弃，只有合法调用进入队列与 64 上限。
                // 有界待办：排队+在途达上限即拒绝（不断连、不阻塞读循环），
                // 取消通知与 ping 仍可即时处理。
                guard let call = await admitToolCall(req) else { continue }
                if requests.count + inFlightCalls >= maxPendingRequests {
                    await sendError(id: req.id ?? NSNull(), code: -32603, message: "请求过多，请稍后重试")
                    continue
                }
                requests.append(call)
                wakeWorker()
                continue
            }
            // 直答类请求内联处理：不占并发槽、不计入待办上限；
            // 写回被背压时读循环自然停止，队列不会增长。
            await handleDirect(req)
        }
        readerFinished = true
        // 客户端已断开：排队但尚未派发的调用直接丢弃。结果已无处投递，
        // 继续执行只会在连接死亡后触发远端副作用（尤其 relay exec）。
        requests.removeAll()
        // 读端结束＝客户端已断开：在途调用的响应无处投递。对齐 AgentMac
        // MCPServer 的 EOF 语义——取消所有在途 task，不让它们在连接死亡后
        // 继续占用会话。远端执行必须经 router.cancel(token) 才会真正终止
        // （task.cancel 不会传播到机器会话的读循环）；cancel 只作用于该
        // token，不会误杀共享同一会话的其他客户端的调用。
        let cancellable = inFlight.map { key, task in
            (task: task, machine: requestMachines[key], token: requestTokens[key])
        }
        for item in cancellable {
            // 已被显式取消（notifications/cancelled）的 task 已向远端发过
            // cancel，跳过避免重复通知；未取消的才补发。
            guard !item.task.isCancelled else { continue }
            item.task.cancel()
            if let machine = item.machine, let token = item.token {
                await router.cancel(machine: machine, token: token)
            }
        }
        wakeWorker()
        await worker.value
        progressContinuation.finish()
        self.progressContinuation = nil
        await progressSender.value
    }

    private struct RPCRequest {
        let id: Any?
        let method: String
        let params: [String: Any]?
        var isNotification: Bool { id == nil }
        var idKey: String { "\(id ?? "null")" }
    }

    /// 已通过参数校验、machine 已剥离的 tools/call：只有它进入待办队列。
    private struct ToolCallRequest {
        let id: Any?
        let idKey: String
        let name: String
        let machine: String
        let arguments: [String: Any]
        let progressToken: Any?
    }

    /// tools/call 准入：校验 name/machine 并剥离 machine。非法者内联回
    /// -32602 返回 nil；早取消者不执行、不应答（MCP：取消后不应答），
    /// 也不进入队列——此时本调用从未发往任何机器，绝不能调用
    /// router.cancel（机器会话多客户端共享，会误杀别人的在途请求）。
    private func admitToolCall(_ req: RPCRequest) async -> ToolCallRequest? {
        guard let params = req.params,
              let name = params["name"] as? String,
              !name.isEmpty else {
            await sendError(id: req.id ?? NSNull(), code: -32602, message: "tools/call 参数非法")
            return nil
        }
        var arguments = params["arguments"] as? [String: Any] ?? [:]
        guard let requestedMachine = arguments.removeValue(forKey: "machine") as? String,
              !requestedMachine.isEmpty else {
            await sendError(id: req.id ?? NSNull(), code: -32602, message: "machine 必填")
            return nil
        }
        // 会话绑定是最外层的授权边界：即使模型构造了其他机器名，
        // 未在允许列表中的调用也不会进入路由队列、不会到达任何被控主机。
        // 绑定里保存的是 relay 复合身份键（主机名（私网IP））；模型常只传
        // 主机名或 IP，这里统一解析回规范标识后再校验并路由。
        var machine = requestedMachine
        if let resolver = machineResolver {
            switch resolver.resolve(requestedMachine) {
            case .matched(let canonical):
                machine = canonical
            case .ambiguous(let candidates):
                await sendError(
                    id: req.id ?? NSNull(), code: -32602,
                    message: "machine「\(requestedMachine)」匹配到多台已绑定主机："
                        + candidates.joined(separator: "、") + "；请填写完整标识")
                return nil
            case .notFound:
                let list = resolver.candidates.isEmpty
                    ? "（无）" : resolver.candidates.joined(separator: "、")
                await sendError(
                    id: req.id ?? NSNull(), code: -32602,
                    message: "machine「\(requestedMachine)」不在本会话绑定的主机列表内，"
                        + "拒绝执行。可用 machine：\(list)")
                return nil
            }
        }
        let key = req.idKey
        if let index = earlyCancellations.firstIndex(of: key) {
            earlyCancellations.remove(at: index)
            return nil
        }
        return ToolCallRequest(id: req.id, idKey: key, name: name, machine: machine,
                               arguments: arguments,
                               progressToken: (params["_meta"] as? [String: Any])?["progressToken"])
    }

    /// 取下一条可派发调用；无可派发且未到终点则挂起，由读循环（新请求）
    /// 或完成回调（腾出槽位）唤醒。
    private func nextDispatchable() async -> ToolCallRequest? {
        while true {
            if let index = firstDispatchableIndex() { return requests.remove(at: index) }
            if readerFinished && requests.isEmpty && inFlightCalls == 0 { return nil }
            await withCheckedContinuation { self.waiter = $0 }
        }
    }

    /// 队列只含合法 tools/call：需有空闲并发槽，且目标机器当前没有本连接的
    /// 在途调用（同机依序，避免占着槽等 MachineSession gate）。
    private func firstDispatchableIndex() -> Int? {
        guard inFlightCalls < maxConcurrentToolCalls else { return nil }
        for (index, call) in requests.enumerated()
        where (activePerMachine[call.machine] ?? 0) == 0 {
            return index
        }
        return nil
    }

    private func wakeWorker() {
        guard let waiter else { return }
        self.waiter = nil
        waiter.resume()
    }

    /// 直答类请求（initialize/ping/tools/list/未知方法）：
    /// 由读循环内联处理，永不占并发槽、永不进入待办队列。
    private func handleDirect(_ req: RPCRequest) async {
        switch req.method {
        case "initialize":
            await sendResult(id: req.id ?? NSNull(), result: [
                "protocolVersion": "2025-06-18",
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "ada", "version": "0.1.0"],
            ])
        case "ping":
            await sendResult(id: req.id ?? NSNull(), result: [:])
        case "tools/list":
            let tools = ToolCatalog.tools.map { tool -> [String: Any] in
                let schema = (try? JSONSerialization.jsonObject(with: Data(tool.schemaJSON.utf8))) ?? [:]
                return ["name": tool.name, "description": tool.description, "inputSchema": schema]
            }
            await sendResult(id: req.id ?? NSNull(), result: ["tools": tools])
        default:
            await sendError(id: req.id ?? NSNull(), code: -32601, message: "未知方法")
        }
    }

    private func execute(_ call: ToolCallRequest) async {
        let key = call.idKey
        // 取消可能在排队期间送达（读循环与 worker 并发）：真正开始执行时
        // 再查一次早取消表，命中则放弃，不执行、不应答。
        if let index = earlyCancellations.firstIndex(of: key) {
            earlyCancellations.remove(at: index)
            return
        }
        let argsData = (try? JSONSerialization.data(withJSONObject: call.arguments)) ?? Data()
        let token = UUID()
        requestMachines[key] = call.machine
        requestTokens[key] = token
        inFlightCalls += 1
        activePerMachine[call.machine, default: 0] += 1
        let progress = progressContinuation
        // 派发后立即返回：worker 继续消费队列（跨机器并行、最多
        // maxConcurrentToolCalls 个在途）；完成回调递减计数并唤醒 worker。
        let task = Task {
            let box = OutputBox()
            // 无论成功、失败还是取消，都必须清掉登记表并归还并发槽，
            // 避免后续同名请求命中已结束的任务、或槽位泄漏卡死后续派发；
            // 完成后唤醒 worker 接力派发队列中的同机/等槽请求。
            defer {
                self.inFlight.removeValue(forKey: key)
                self.requestMachines.removeValue(forKey: key)
                self.requestTokens.removeValue(forKey: key)
                self.inFlightCalls -= 1
                if let remaining = self.activePerMachine[call.machine], remaining > 1 {
                    self.activePerMachine[call.machine] = remaining - 1
                } else {
                    self.activePerMachine.removeValue(forKey: call.machine)
                }
                self.wakeWorker()
            }
            do {
                let result = try await router.call(machine: call.machine, token: token, tool: call.name, arguments: argsData) { stream, data in
                    box.append(stream, data)
                    guard let progress = progress, let progressToken = call.progressToken else { return }
                    // 同步回调不在 actor 上：进度经有界流投递给唯一发送任务，
                    // 写出串行化且消费者过慢时丢旧保新（进度仅 advisory）。
                    progress.yield([
                        "jsonrpc": "2.0",
                        "method": "notifications/progress",
                        "params": [
                            "progressToken": progressToken,
                            "progress": box.totalBytes,
                            "message": String(decoding: data, as: UTF8.self),
                        ],
                    ])
                }
                let resultObject = (try? JSONSerialization.jsonObject(with: result)) as? [String: Any] ?? [:]
                let text = renderText(tool: call.name, result: resultObject,
                                      stdout: box.stdout, stderr: box.stderr)
                var content: [String: Any] = [
                    "content": [["type": "text", "text": text]],
                    "isError": false,
                ]
                // 直连 exec 的输出放在结果里只为渲染文本；structuredContent
                // 保持与 relay 路径相同的契约（exitCode/truncated）。
                var structured = resultObject
                if call.name == "exec" {
                    structured.removeValue(forKey: "stdout")
                    structured.removeValue(forKey: "stderr")
                }
                if !structured.isEmpty { content["structuredContent"] = structured }
                await self.sendResult(id: call.id ?? NSNull(), result: content)
            } catch let error as MachineSessionError {
                // MCP：请求已取消时不得再发送响应（早取消路径同样静默）。
                guard !Task.isCancelled else { return }
                await self.sendResult(id: call.id ?? NSNull(), result: [
                    "content": [["type": "text", "text": self.describe(error)]],
                    "isError": true,
                ])
            } catch {
                guard !Task.isCancelled else { return }
                await self.sendResult(id: call.id ?? NSNull(), result: [
                    "content": [["type": "text", "text": "工具调用失败: \(error)"]],
                    "isError": true,
                ])
            }
        }
        inFlight[key] = task
    }

    private func handleNotification(_ req: RPCRequest) async {
        guard req.method == "notifications/cancelled",
              let id = req.params?["requestId"] else { return }
        let key = "\(id)"
        if let task = inFlight[key] {
            task.cancel()
            if let machine = requestMachines[key], let token = requestTokens[key] {
                await router.cancel(machine: machine, token: token)
            }
        } else if !earlyCancellations.contains(key) {
            earlyCancellations.append(key)
            if earlyCancellations.count > maxPendingRequests {
                earlyCancellations.removeFirst()
            }
        }
    }

    private func sendResult(id: Any, result: [String: Any]) async {
        await sendPayload(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func sendError(id: Any, code: Int, message: String) async {
        await sendPayload(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    private func sendPayload(_ object: [String: Any]) async {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(0x0a)
        try? await write(data)
    }

    private func describe(_ error: MachineSessionError) -> String {
        switch error {
        case .unknownMachine: return "机器离线或未注册"
        case .closed: return "通道已关闭"
        case .protocolError(let message): return message
        case .toolError(_, let message): return message
        }
    }
}

/// 收集流式输出（stdout/stderr 分桶），onOutput 来自会话读循环，
/// 与主 worker 可能并发，故用锁保护。
private final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var out = Data()
    private var err = Data()

    func append(_ stream: String, _ data: Data) {
        lock.lock()
        if stream == "ada/stderr" { err.append(data) } else { out.append(data) }
        lock.unlock()
    }

    var stdout: Data { lock.lock(); defer { lock.unlock() }; return out }
    var stderr: Data { lock.lock(); defer { lock.unlock() }; return err }
    var totalBytes: Int { lock.lock(); defer { lock.unlock() }; return out.count + err.count }
}

/// 结果 → 文本 content：exec 拼接流式 stdout/stderr 与退出信息，
/// file_read 解码 base64，其余工具输出格式化 JSON。
private func renderText(tool: String, result: [String: Any], stdout: Data, stderr: Data) -> String {
    if tool == "exec" {
        // relay 路径的 stdout/stderr 经流式通知到达；直连路径把它们放在结果里。
        var text = String(decoding: stdout, as: UTF8.self)
        if text.isEmpty, let directOut = result["stdout"] as? String {
            text = directOut
        }
        if !stderr.isEmpty {
            text += "\n[stderr]\n" + String(decoding: stderr, as: UTF8.self)
        } else if let directErr = result["stderr"] as? String, !directErr.isEmpty {
            text += "\n[stderr]\n" + directErr
        }
        if let code = result["exitCode"] as? Int, code != 0 { text += "\n[exitCode] \(code)" }
        if result["truncated"] as? Bool == true { text += "\n[truncated]" }
        return text
    }
    if tool == "file_read", let b64 = result["data"] as? String,
       let data = Data(base64Encoded: b64), let text = String(data: data, encoding: .utf8) {
        return text
    }
    if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]),
       let text = String(data: data, encoding: .utf8) {
        return text
    }
    return "\(result)"
}
