// ControlChannel.swift
// 与 claude CLI 之间的 stdio 控制通道（设计文档 §6.5 / §6.7）。
//
// 职责：
// - 消费 ClaudeStreamItem：
//   * .permissionRequest → 通过 PermissionPrompting 询问用户，把决定写成 control_response；
//   * .controlRequest（非 can_use_tool）→ 回错误 control_response，绝不崩溃、绝不中断进程；
//   * .controlCancelRequest → 撤回对应的权限询问，本身不回写；
//   * .controlResponse → 按 request_id 匹配 App 主动请求（interrupt / set_model /
//     set_permission_mode）并恢复等待，只有 subtype == "success" 视为成功；
//   * .event / .unknown / .invalid → 忽略，不产生任何输出（未知输入 fail closed）；
// - App 主动请求：写出 control_request（request_id 为每次新生成的 UUID），
//   等待同 id 的 control_response；超时（默认 5 秒）返回 false，不重试、不风暴。
//
// 并发语义：actor 串行化内部状态；等待回执期间（checked continuation）actor 可重入，
// 因此多个 App 请求可以并发等待，回执按 request_id 精确匹配、互不串线。
// 权限询问的串行呈现由 PermissionCoordinator 保证，本类只负责转发与回写。
//
// 序列化约定：所有写出的行都是「紧凑 + 键排序」JSON + "\n"（NDJSON，UTF-8），
// write 闭包一次性收到完整一行，调用方直接写入 claude 的 stdin。
//
// fail closed：权限询问异常、未知 subtype、回执非法、超时一律按拒绝 / 失败处理；
// 本类没有任何可崩溃分支（无 try! / as!），序列化失败时安静放弃该次写出。

import Foundation

/// claude CLI 的 stdio 控制通道。
public actor ControlChannel {

    /// 写出闭包：参数为完整的一行 NDJSON（含行尾换行）。
    private let write: @Sendable (Data) async -> Void
    /// App 主动请求等待回执的时长（秒）；到期即失败（fail closed，不重试）。
    private let requestTimeout: TimeInterval
    /// 权限询问实现（生产为 PermissionCoordinator，测试注入桩）。
    private let prompter: any PermissionPrompting
    /// 等待回执的 App 请求：request_id → 挂起的调用续体。
    private var pendingRequests: [String: CheckedContinuation<Bool, Never>] = [:]
    /// 每个等待请求的超时任务；回执到达或超时后移除并取消。
    private var timeoutTasks: [String: Task<Void, Never>] = [:]

    /// 创建控制通道。
    ///
    /// - Parameters:
    ///   - write: 写出一行 NDJSON 的闭包（通常写入进程 stdin）。
    ///   - requestTimeout: App 主动请求等待回执的秒数，默认 5（设计文档 §6.7）。
    ///   - prompter: 权限询问实现；生产传 PermissionCoordinator。
    public init(write: @escaping @Sendable (Data) async -> Void,
                requestTimeout: TimeInterval = 5,
                prompter: any PermissionPrompting) {
        self.write = write
        self.requestTimeout = requestTimeout
        self.prompter = prompter
    }

    // MARK: - 处理 CLI 输入

    /// 处理一条来自 stdout 的解码结果。
    public func handle(_ item: ClaudeStreamItem) async {
        switch item {
        case .permissionRequest(let requestID, let request):
            await answerPermission(requestID: requestID, request: request)
        case .controlRequest(let request):
            await answerControlRequest(request)
        case .controlCancelRequest(let requestID):
            // CLI 撤回请求：协调器以拒绝恢复挂起的询问；撤回本身无需回写。
            await prompter.cancel(requestID)
        case .controlResponse(let requestID, let responseJSON):
            _ = await handleControlResponse(requestID: requestID, responseJSON: responseJSON)
        case .event, .unknown, .invalid:
            // 业务事件与未知 / 非法输入不产生控制输出（未知输入 fail closed）。
            break
        }
    }

    /// 处理 CLI 对 App 主动请求的回执：按 request_id 匹配并恢复等待。
    ///
    /// - 返回值与恢复值一致：匹配到等待中的请求时为 `response.subtype == "success"`；
    ///   没有匹配（未知 id、已超时、已撤回）时返回 false，不产生副作用；
    /// - responseJSON 非法时按失败（false）恢复，避免请求悬置到超时。
    @discardableResult
    public func handleControlResponse(requestID: String, responseJSON: String) async -> Bool {
        guard let continuation = pendingRequests.removeValue(forKey: requestID) else {
            return false
        }
        // 先移除再取消计时器再 resume：任何路径都只会 resume 一次。
        timeoutTasks.removeValue(forKey: requestID)?.cancel()
        let success = Self.responseSubtype(in: responseJSON) == "success"
        continuation.resume(returning: success)
        return success
    }

    // MARK: - App 主动请求

    /// 中断当前轮次（Esc / 停止按钮，不杀进程）。返回 CLI 是否回执成功；超时 false。
    public func interrupt() async -> Bool {
        await performRequest(["subtype": "interrupt"])
    }

    /// 会话内切换模型。返回 CLI 是否回执成功；超时 false。
    public func setModel(_ model: String) async -> Bool {
        await performRequest(["subtype": "set_model", "model": model])
    }

    /// 会话内切换权限模式（使用 CLI 取值，见 PermissionMode.cliValue）。
    public func setPermissionMode(_ mode: PermissionMode) async -> Bool {
        await performRequest(["subtype": "set_permission_mode", "mode": mode.cliValue])
    }

    /// 发送一条 App 发起的 control_request 并等待同 request_id 的回执。
    ///
    /// - request_id 每次新生成 UUID，绝不复用，避免并发请求串线；
    /// - 先注册续体与超时、再异步写出：写闭包慢也不会丢失早到的回执；
    /// - 超时或无法序列化时返回 false（fail closed，不重试）。
    private func performRequest(_ request: [String: Any]) async -> Bool {
        let requestID = UUID().uuidString
        let object: [String: Any] = [
            "type": "control_request",
            "request_id": requestID,
            "request": request,
        ]
        guard let line = Self.line(from: object) else { return false }
        return await withCheckedContinuation { continuation in
            pendingRequests[requestID] = continuation
            startTimeout(for: requestID)
            let write = self.write
            // 卸下 actor 后写出：写闭包属于外部（进程 stdin），不阻塞其它请求。
            Task {
                await write(line)
            }
        }
    }

    // MARK: - CLI 请求应答

    /// 询问用户并把决定回写为 control_response（设计文档 §6.5 的精确形状）。
    ///
    /// allowOnce / allowSession → `{"behavior":"allow"}`；
    /// deny → `{"behavior":"deny","message":<决定文案，缺省「用户拒绝」>}`。
    private func answerPermission(requestID: String, request: PermissionRequest) async {
        let decision = await prompter.ask(request)
        let response: [String: Any]
        switch decision.choice {
        case .allowOnce, .allowSession:
            response = ["behavior": "allow"]
        case .deny:
            response = ["behavior": "deny", "message": decision.message ?? "用户拒绝"]
        }
        let object: [String: Any] = [
            "type": "control_response",
            "response": [
                "subtype": "success",
                "request_id": requestID,
                "response": response,
            ] as [String: Any],
        ]
        await send(object)
    }

    /// 回应 CLI 发起的控制请求。
    ///
    /// - can_use_tool：解码器通常已把它映射为 .permissionRequest；这里作为防御路径，
    ///   从 requestJSON 还原权限询问（解析失败则回错误，fail closed）；
    /// - 其它 subtype（initialize 等）：回 error control_response，不中断进程。
    private func answerControlRequest(_ request: ControlRequest) async {
        if request.subtype == "can_use_tool",
           let permission = Self.permissionRequest(from: request) {
            await answerPermission(requestID: request.requestID, request: permission)
            return
        }
        let object: [String: Any] = [
            "type": "control_response",
            "response": [
                "subtype": "error",
                "request_id": request.requestID,
                "error": "不支持的控制请求：\(request.subtype)",
            ] as [String: Any],
        ]
        await send(object)
    }

    // MARK: - 私有实现

    /// 把 JSON 对象序列化为一行（紧凑 + 键排序 + UTF-8 + "\n"）并写出。
    /// 序列化失败时安静放弃（对象只含字符串字典，正常不会失败）。
    private func send(_ object: [String: Any]) async {
        guard let line = Self.line(from: object) else { return }
        await write(line)
    }

    /// 把 JSON 对象编码为「紧凑 + 键排序」的一行 NDJSON。
    ///
    /// - .sortedKeys：相同语义产出稳定文本，方便测试断言与日志比对；
    /// - .withoutEscapingSlashes：保留路径中的 `/`，避免显示成 `\/`；
    /// - 末尾追加 "\n"：stdin 按行解析，一行即一条完整消息。
    private static func line(from object: [String: Any]) -> Data? {
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: options) else {
            return nil
        }
        var line = data
        line.append(0x0A) // "\n"
        return line
    }

    /// 从 ControlRequest.requestJSON 还原 can_use_tool 权限询问；非法 JSON 返回 nil。
    private static func permissionRequest(from request: ControlRequest) -> PermissionRequest? {
        guard let data = request.requestJSON.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["subtype"] as? String == "can_use_tool" else {
            return nil
        }
        let input = object["input"] ?? [String: Any]()
        let inputData = try? JSONSerialization.data(withJSONObject: input,
                                                    options: [.sortedKeys,
                                                              .withoutEscapingSlashes,
                                                              .fragmentsAllowed])
        let inputJSON = inputData.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return PermissionRequest(id: request.requestID,
                                 toolName: object["tool_name"] as? String ?? "unknown",
                                 inputJSON: inputJSON,
                                 toolUseID: object["tool_use_id"] as? String,
                                 requestedAt: Date())
    }

    /// control_response 的 subtype（"success" / "error"）；非法 JSON 返回 nil。
    private static func responseSubtype(in responseJSON: String) -> String? {
        guard let data = responseJSON.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        return object["subtype"] as? String
    }

    /// 为等待中的请求启动超时：到期仍无回执则恢复 false 并清理。
    private func startTimeout(for requestID: String) {
        let timeout = self.requestTimeout
        // 弱引用 self：通道释放后任务自然结束，不让计时器延长其生命周期。
        timeoutTasks[requestID] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            await self?.expire(requestID: requestID)
        }
    }

    /// 超时到期：若请求仍在等待，以 false（失败）恢复（fail closed）。
    private func expire(requestID: String) {
        timeoutTasks.removeValue(forKey: requestID)
        guard let continuation = pendingRequests.removeValue(forKey: requestID) else { return }
        continuation.resume(returning: false)
    }
}
