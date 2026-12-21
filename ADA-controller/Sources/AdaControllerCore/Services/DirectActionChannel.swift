// DirectActionChannel.swift
// 直连操作的本机审批通道：helper 只能提交申请并等待 App 的用户批准。
//
// 设计：
// - Unix domain socket（会话级路径，socket 0600；/tmp 为系统共享目录），
//   不开任何网络监听；连接建立后校验对端代码签名，只接受同一 Team ID 的进程
//   （随包 ada-mcp helper）；无签名/ad-hoc 开发构建退回文件权限边界；
// - 单行 JSON 请求/响应；请求包含机器 UUID、工具名与完整参数；
// - App 侧 DirectActionServer 校验会话绑定与机器 UUID，交给 DirectActionApproval，
//   用户批准后才调用注入的执行器（真实 SSH 执行在 App 进程内）；
// - helper 侧 DirectActionProxy 只做转发，没有任何凭据或自动放行能力；
// - 取消：helper 关闭连接并在独立连接上发送 cancel 行，服务端拒绝未决审批。

import Darwin
import Foundation
import Security

/// App 侧执行器：只接受已批准的操作。
public protocol DirectActionExecuting: Sendable {
    /// 返回工具结果 JSON（必须序列化为 JSON 对象）。
    func execute(_ action: ApprovedDirectAction) async throws -> Data
}

/// 复合路由：按机器名把调用分流到 relay 路由或直连审批代理。
public actor CompositeMachineRouter: MachineRouting {
    private let relay: (any MachineRouting)?
    private let direct: (any MachineRouting)?
    private let directNames: Set<String>

    public init(relay: (any MachineRouting)?,
                direct: (any MachineRouting)?,
                directNames: Set<String>) {
        self.relay = relay
        self.direct = direct
        self.directNames = directNames
    }

    public func call(machine: String, token: UUID, tool: String, arguments: Data,
                     onOutput: (@Sendable (String, Data) -> Void)?) async throws -> Data {
        if directNames.contains(machine) {
            guard let direct else { throw MachineSessionError.unknownMachine }
            return try await direct.call(machine: machine, token: token, tool: tool,
                                         arguments: arguments, onOutput: onOutput)
        }
        guard let relay else { throw MachineSessionError.unknownMachine }
        return try await relay.call(machine: machine, token: token, tool: tool,
                                    arguments: arguments, onOutput: onOutput)
    }

    public func cancel(machine: String, token: UUID) async {
        if directNames.contains(machine) {
            await direct?.cancel(machine: machine, token: token)
        } else {
            await relay?.cancel(machine: machine, token: token)
        }
    }

    public func statuses(machines: [String]) async -> [MachineStatus] {
        let relayNames = machines.filter { !directNames.contains($0) }
        let directNames = machines.filter { self.directNames.contains($0) }
        var result: [MachineStatus] = []
        if let relay, !relayNames.isEmpty {
            result += await relay.statuses(machines: relayNames)
        }
        if let direct, !directNames.isEmpty {
            result += await direct.statuses(machines: directNames)
        } else {
            result += directNames.map {
                MachineStatus(name: $0, state: .unknown, channels: 0)
            }
        }
        return result
    }

    public func refresh(machines: [String]) async {
        let relayNames = machines.filter { !directNames.contains($0) }
        let directNames = machines.filter { self.directNames.contains($0) }
        if let relay, !relayNames.isEmpty { await relay.refresh(machines: relayNames) }
        if let direct, !directNames.isEmpty { await direct.refresh(machines: directNames) }
    }

    public func reapIdle() async {
        await relay?.reapIdle()
        await direct?.reapIdle()
    }

    public func shutdown() async {
        await relay?.shutdown()
        await direct?.shutdown()
    }
}

// MARK: - App 侧服务端

/// 会话级审批服务端：Unix domain socket + 用户批准 + 执行。
public actor DirectActionServer {
    public typealias MachineProvider = @Sendable (UUID) -> DirectMachine?

    private let socketPath: String
    private let sessionID: UUID
    private var allowedMachines: Set<UUID>
    /// 允许申请审批的中继机器名集合（relayTool 请求）。
    private let allowedRelayMachines: Set<String>
    private let machineProvider: MachineProvider
    private let approval: DirectActionApproval
    private let executor: any DirectActionExecuting
    /// 开发构建（ad-hoc/未签名）下允许连接审批 socket 的 helper 可执行文件路径；
    /// 正式签名构建仍以同 Team ID 为边界。
    private let trustedHelperPath: String?

    private var listenFD: Int32 = -1
    private var acceptTask: Task<Void, Never>?
    private var openFDs: Set<Int32> = []
    /// 已批准、正在执行的操作：取消消息/关闭会话时可终止本地 ssh。
    private struct ExecutionHandle {
        let task: Task<ExecutionOutcome, Never>
        let machineID: UUID
        let signature: String
    }
    private var executing: [UUID: ExecutionHandle] = [:]
    private var executingByMachine: [UUID: Set<UUID>] = [:]
    /// 相同「机器+工具+规范化参数」的在飞执行：CLI 重试或重复点击共享同一次执行。
    private var inFlightBySignature: [String: Task<ExecutionOutcome, Never>] = [:]
    private var stopped = false

    /// 一次直连操作的最终结果（成功 JSON 或错误文案）。
    private struct ExecutionOutcome: Sendable {
        let result: Data?
        let message: String?
    }

    public init(socketPath: String,
                sessionID: UUID,
                allowedMachines: Set<UUID>,
                machineProvider: @escaping MachineProvider,
                approval: DirectActionApproval,
                executor: any DirectActionExecuting,
                allowedRelayMachines: Set<String> = [],
                trustedHelperPath: String? = nil) {
        self.socketPath = socketPath
        self.sessionID = sessionID
        self.allowedMachines = allowedMachines
        self.allowedRelayMachines = allowedRelayMachines
        self.machineProvider = machineProvider
        self.approval = approval
        self.executor = executor
        self.trustedHelperPath = trustedHelperPath
    }

    public func start() throws {
        guard !stopped, listenFD < 0 else { return }
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DirectChannelError.socket("socket 创建失败") }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let pathBytes = Array(socketPath.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd)
            throw DirectChannelError.socket("审批通道路径过长")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            pathBytes.withUnsafeBytes { source in
                destination.copyBytes(from: source.prefix(destination.count))
            }
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            close(fd)
            throw DirectChannelError.socket("审批通道 bind 失败：\(String(cString: strerror(errno)))")
        }
        guard chmod(socketPath, 0o600) == 0 else {
            close(fd)
            unlink(socketPath)
            throw DirectChannelError.socket("审批通道权限设置失败：\(String(cString: strerror(errno)))")
        }
        guard listen(fd, 4) == 0 else {
            close(fd)
            throw DirectChannelError.socket("审批通道 listen 失败")
        }
        listenFD = fd
        acceptTask = Task.detached { [weak self] in
            await self?.acceptLoop(fd)
        }
    }

    /// 直连机器被删除：立即撤销绑定并拒绝其未决审批，同时终止已在执行的 ssh。
    public func invalidate(machineID: UUID) async {
        allowedMachines.remove(machineID)
        await approval.cancelAll(machineID: machineID, reason: "直连机器已删除")
        if let ids = executingByMachine[machineID] {
            for id in Array(ids) {
                cancelExecution(id)
            }
        }
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        acceptTask?.cancel()
        acceptTask = nil
        for handle in executing.values { handle.task.cancel() }
        executing.removeAll()
        executingByMachine.removeAll()
        if listenFD >= 0 {
            shutdown(listenFD, SHUT_RDWR)
            close(listenFD)
            listenFD = -1
        }
        for fd in openFDs { close(fd) }
        openFDs.removeAll()
        unlink(socketPath)
    }

    // MARK: - 连接处理

    /// 只接受与本进程同 Team ID 的代码签名对端（随包 ada-mcp helper）。
    /// 无签名/ad-hoc 开发构建没有 Team ID：若已知 helper 路径则校验对端可执行
    /// 文件路径一致；未知时退回 socket 0600/私有目录 0700 的文件权限边界。
    private func isTrustedPeer(fd: Int32) -> Bool {
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid > 0 else {
            return false
        }
        if let ownTeam = Self.teamIdentifier(forPID: getpid()) {
            guard let peerTeam = Self.teamIdentifier(forPID: pid) else {
                return false
            }
            return peerTeam == ownTeam
        }
        // 只有本进程确实是 ad-hoc/未签名时才进入开发构建降级路径；
        // 正式签名构建读取自身 Team ID 失败必须 fail closed。
        guard Self.selfIsAdHocOrUnsigned() else { return false }
        if let expected = trustedHelperPath, !expected.isEmpty {
            guard let peerPath = Self.executablePath(forPID: pid) else { return false }
            return URL(fileURLWithPath: peerPath).standardizedFileURL.path
                == URL(fileURLWithPath: expected).standardizedFileURL.path
        }
        return true
    }

    /// 读取进程可执行文件路径（macOS libproc）。
    private static func executablePath(forPID pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    /// 判断本进程是否为 ad-hoc/未签名构建（此时没有 Team ID 可比）。
    private static func selfIsAdHocOrUnsigned() -> Bool {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return false }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
              let staticCode else { return false }
        var information: CFDictionary?
        let status = SecCodeCopySigningInformation(
            staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
        if status == errSecCSUnsigned { return true }
        guard status == errSecSuccess,
              let info = information as? [String: Any],
              let flags = info[kSecCodeInfoFlags as String] as? NSNumber else {
            return false
        }
        // kSecCodeSignatureAdhoc = 0x0002、LinkerSigned = 0x00020000
        //（Security/CSCommon.h）；Swift 未导出 C 枚举名。两者都没有 Team ID，
        // 属开发构建，可退回文件权限边界。
        let adhocOrLinkerSigned: UInt32 = 0x0002 | 0x0002_0000
        return flags.uint32Value & adhocOrLinkerSigned != 0
    }

    /// 读取指定进程的 Team ID；未签名/ad-hoc 进程返回 nil。
    private static func teamIdentifier(forPID pid: pid_t) -> String? {
        var code: SecCode?
        let attributes = [kSecGuestAttributePid as String: pid] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
              let code else {
            return nil
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
              let staticCode else {
            return nil
        }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(
            staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let info = information as? [String: Any] else {
            return nil
        }
        return info[kSecCodeInfoTeamIdentifier as String] as? String
    }

    private func acceptLoop(_ fd: Int32) async {
        while !stopped {
            let client = await SocketLineIO.acceptAsync(fd: fd)
            if client < 0 { return }
            openFDs.insert(client)
            Task.detached { [weak self] in
                await self?.handleConnection(client)
            }
        }
    }

    private func handleConnection(_ fd: Int32) async {
        defer {
            closeFD(fd)
        }
        guard isTrustedPeer(fd: fd) else { return }
        while !stopped {
            guard let line = await SocketLineIO.readLineAsync(fd: fd) else { break }
            guard let parsed = try? JSONSerialization.jsonObject(with: line),
                  let object = parsed as? [String: Any] else { continue }
            if let cancel = object["cancel"] as? String, let id = UUID(uuidString: cancel) {
                await approval.withdraw(requestID: id)
                cancelExecution(id)
                continue
            }
            await handleRequest(object, fd: fd)
        }
    }

    /// 幂等关闭：stop() 与连接收尾可能竞争，避免对已复用的 fd 二次 close。
    private func closeFD(_ fd: Int32) {
        if openFDs.remove(fd) != nil {
            close(fd)
        }
    }

    private func handleRequest(_ object: [String: Any], fd: Int32) async {
        if object["kind"] as? String == "relayTool" {
            await handleRelayRequest(object, fd: fd)
            return
        }
        guard let idString = object["id"] as? String,
              let requestID = UUID(uuidString: idString),
              let machineString = object["machine"] as? String,
              let machineID = UUID(uuidString: machineString),
              let tool = object["tool"] as? String, !tool.isEmpty else {
            try? await SocketLineIO.writeAsync(fd: fd,
                                               object: ["ok": false, "message": "请求格式非法"])
            return
        }
        guard allowedMachines.contains(machineID),
              let machine = machineProvider(machineID), machine.id == machineID else {
            try? await SocketLineIO.writeAsync(fd: fd, object: [
                "id": idString, "ok": false,
                "message": "机器不在本会话绑定内或已被删除",
            ])
            return
        }
        let arguments = (object["arguments"] as? [String: Any]) ?? [:]
        let argumentsData = (try? JSONSerialization.data(withJSONObject: arguments)) ?? Data("{}".utf8)

        let signature = Self.signature(machineID: machine.id, tool: tool,
                                       arguments: argumentsData)
        if let shared = inFlightBySignature[signature] {
            // 相同操作正在审批/执行：共享结果，不再生成第二个审批或第二次执行。
            trackExecution(requestID, task: shared, machineID: machine.id, signature: signature)
            let outcome = await shared.value
            untrackExecution(requestID)
            await respond(outcome, idString: idString, fd: fd)
            return
        }

        let task = Task<ExecutionOutcome, Never> { [approval, executor, machineProvider] in
            // 只读工具直接放行（不产生审批请求）；其余工具必须经用户逐次确认。
            let action: ApprovedDirectAction
            if let direct = await approval.authorizeReadOnly(sessionID: sessionID,
                                                             machineID: machine.id,
                                                             machineName: machine.name,
                                                             tool: tool,
                                                             arguments: argumentsData,
                                                             requestID: requestID) {
                action = direct
            } else {
                let outcome = await approval.submit(sessionID: sessionID,
                                                    machineID: machine.id,
                                                    machineName: machine.name,
                                                    tool: tool,
                                                    arguments: argumentsData,
                                                    requestID: requestID)
                switch outcome {
                case .denied(let reason):
                    return ExecutionOutcome(result: nil, message: reason)
                case .allowed(let approved):
                    action = approved
                }
            }
            // 执行前再次确认 UUID 仍有效。
            guard let current = machineProvider(action.machineID),
                  current.id == action.machineID else {
                return ExecutionOutcome(result: nil, message: "机器已被删除，拒绝执行")
            }
            do {
                let data = try await executor.execute(action)
                return ExecutionOutcome(result: data, message: nil)
            } catch is CancellationError {
                return ExecutionOutcome(result: nil, message: "操作已取消")
            } catch {
                return ExecutionOutcome(result: nil,
                                       message: error.localizedDescription)
            }
        }
        inFlightBySignature[signature] = task
        trackExecution(requestID, task: task, machineID: machine.id, signature: signature)
        let outcome = await task.value
        untrackExecution(requestID)
        inFlightBySignature.removeValue(forKey: signature)
        await respond(outcome, idString: idString, fd: fd)
    }

    /// 处理中继远程工具审批申请：App 只批准/拒绝，执行由 helper 经 relay 完成。
    private func handleRelayRequest(_ object: [String: Any], fd: Int32) async {
        guard let idString = object["id"] as? String,
              let requestID = UUID(uuidString: idString),
              let machine = object["machine"] as? String,
              !machine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let tool = object["tool"] as? String, !tool.isEmpty else {
            try? await SocketLineIO.writeAsync(fd: fd,
                                               object: ["ok": false, "message": "请求格式非法"])
            return
        }
        let machineName = machine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard allowedRelayMachines.contains(machineName) else {
            try? await SocketLineIO.writeAsync(fd: fd, object: [
                "id": idString, "ok": false, "message": "机器不在本会话绑定内",
            ])
            return
        }
        let arguments = (object["arguments"] as? [String: Any]) ?? [:]
        let argumentsData = (try? JSONSerialization.data(withJSONObject: arguments)) ?? Data("{}".utf8)
        let outcome = await approval.submitRelay(sessionID: sessionID,
                                                machineName: machineName,
                                                tool: tool,
                                                arguments: argumentsData,
                                                requestID: requestID)
        switch outcome {
        case .allowed:
            try? await SocketLineIO.writeAsync(fd: fd, object: [
                "id": idString, "ok": true, "approved": true,
            ])
        case .denied(let reason):
            try? await SocketLineIO.writeAsync(fd: fd, object: [
                "id": idString, "ok": false, "message": reason,
            ])
        }
    }

    /// 记录在飞执行；同一任务可被多个请求共享（同签名去重）。
    private func trackExecution(_ requestID: UUID,
                                task: Task<ExecutionOutcome, Never>,
                                machineID: UUID,
                                signature: String) {
        executing[requestID] = ExecutionHandle(task: task, machineID: machineID, signature: signature)
        executingByMachine[machineID, default: []].insert(requestID)
    }

    private func untrackExecution(_ requestID: UUID) {
        guard let handle = executing.removeValue(forKey: requestID) else { return }
        if var ids = executingByMachine[handle.machineID] {
            ids.remove(requestID)
            if ids.isEmpty {
                executingByMachine.removeValue(forKey: handle.machineID)
            } else {
                executingByMachine[handle.machineID] = ids
            }
        }
    }

    /// 取消单个请求；共享任务只有最后一个引用取消时才真正终止，
    /// 避免第二个请求取消时连带取消第一个。
    private func cancelExecution(_ requestID: UUID) {
        guard let handle = executing[requestID] else { return }
        untrackExecution(requestID)
        let stillReferenced = executing.values.contains { $0.signature == handle.signature }
        if !stillReferenced {
            inFlightBySignature.removeValue(forKey: handle.signature)
            handle.task.cancel()
        }
    }

    private func respond(_ outcome: ExecutionOutcome, idString: String, fd: Int32) async {
        if let resultData = outcome.result {
            let resultObject = (try? JSONSerialization.jsonObject(with: resultData)) ?? [:]
            try? await SocketLineIO.writeAsync(fd: fd, object: [
                "id": idString, "ok": true, "result": resultObject,
            ])
        } else {
            try? await SocketLineIO.writeAsync(fd: fd, object: [
                "id": idString, "ok": false,
                "message": outcome.message ?? "工具调用失败",
            ])
        }
    }

    /// 规范化参数（键排序）后再生成签名，保证同一请求的 JSON 顺序差异不影响去重。
    private static func signature(machineID: UUID, tool: String, arguments: Data) -> String {
        let canonical: Data
        if let object = try? JSONSerialization.jsonObject(with: arguments),
           let sorted = try? JSONSerialization.data(withJSONObject: object,
                                                    options: [.sortedKeys]) {
            canonical = sorted
        } else {
            canonical = arguments
        }
        return machineID.uuidString.lowercased() + "|" + tool + "|"
            + canonical.base64EncodedString()
    }
}

// MARK: - helper 侧代理

/// helper 侧直连路由：把 tools/call 转成审批申请，等待 App 返回结果。
public actor DirectActionProxy: MachineRouting {
    private let socketPath: String
    private let idsByName: [String: UUID]
    /// token → (机器名, helper 请求 ID, 连接 fd)
    private var inFlight: [UUID: (machine: String, requestID: UUID, fd: Int32)] = [:]
    private var openFDs: Set<Int32> = []

    public init(socketPath: String, machines: [HelperDirectMachine]) {
        self.socketPath = socketPath
        self.idsByName = Dictionary(uniqueKeysWithValues: machines.map { ($0.name, $0.id) })
    }

    public func call(machine: String, token: UUID, tool: String, arguments: Data,
                     onOutput: (@Sendable (String, Data) -> Void)?) async throws -> Data {
        guard let machineID = idsByName[machine] else {
            throw MachineSessionError.unknownMachine
        }
        let requestID = UUID()
        let payloadArguments = (try? JSONSerialization.jsonObject(with: arguments)) as? [String: Any] ?? [:]
        let request: [String: Any] = [
            "id": requestID.uuidString.lowercased(),
            "machine": machineID.uuidString.lowercased(),
            "name": machine,
            "tool": tool,
            "arguments": payloadArguments,
        ]
        // 先登记 inFlight，再等待 connect：cancel 若在连接期间到达也能按
        // requestID 通知服务端撤回，避免取消丢失后仍进入审批/执行。
        inFlight[token] = (machine, requestID, -1)
        let fd: Int32
        do {
            fd = try await connect()
        } catch {
            inFlight.removeValue(forKey: token)
            throw error
        }
        openFDs.insert(fd)
        if var entry = inFlight[token] {
            entry.fd = fd
            inFlight[token] = entry
        }
        defer {
            inFlight.removeValue(forKey: token)
            closeFD(fd)
        }
        try await SocketLineIO.writeAsync(fd: fd, object: request)
        guard let line = await SocketLineIO.readLineAsync(fd: fd),
              let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            throw MachineSessionError.closed
        }
        if object["ok"] as? Bool == true {
            let result = object["result"] ?? [:]
            return try JSONSerialization.data(withJSONObject: result)
        }
        let message = object["message"] as? String ?? "直连操作未获批准"
        throw MachineSessionError.toolError(code: -32000, message: message)
    }

    public func cancel(machine: String, token: UUID) async {
        guard let entry = inFlight[token], let machineID = idsByName[machine] else { return }
        // 在独立连接上通知服务端拒绝未决审批；原调用会在收到 denied 后自然返回。
        if let cancelFD = try? await connect() {
            openFDs.insert(cancelFD)
            let cancel: [String: Any] = [
                "cancel": entry.requestID.uuidString.lowercased(),
                "machine": machineID.uuidString.lowercased(),
            ]
            try? await SocketLineIO.writeAsync(fd: cancelFD, object: cancel)
            closeFD(cancelFD)
        }
    }

    public func statuses(machines: [String]) async -> [MachineStatus] {
        machines.map { MachineStatus(name: $0, state: .unknown, channels: 0) }
    }

    public func refresh(machines: [String]) async {}
    public func reapIdle() async {}

    public func shutdown() async {
        for entry in inFlight.values { closeFD(entry.fd) }
        inFlight.removeAll()
        for fd in openFDs { close(fd) }
        openFDs.removeAll()
    }

    /// 幂等关闭：连接已由调用方关闭时不会重复 close 可能被复用的 fd。
    private func closeFD(_ fd: Int32) {
        if openFDs.remove(fd) != nil {
            close(fd)
        }
    }

    private func connect() async throws -> Int32 {
        let path = socketPath
        let fd = await SocketLineIO.runOnQueue { SocketLineIO.connect(path: path) }
        guard fd >= 0 else {
            throw MachineSessionError.toolError(
                code: -32000,
                message: "无法连接本机审批通道（会话可能已结束）")
        }
        return fd
    }
}

/// helper 侧中继远程工具审批路由：先申请审批，获批后才调用 relay 路由器。
public actor RelayApprovalRouter: MachineRouting {
    private let socketPath: String
    private let relay: any MachineRouting
    /// token → (机器名, helper 请求 ID, 连接 fd)
    private var inFlight: [UUID: (machine: String, requestID: UUID, fd: Int32)] = [:]
    private var openFDs: Set<Int32> = []

    public init(socketPath: String, relay: any MachineRouting) {
        self.socketPath = socketPath
        self.relay = relay
    }

    public func call(machine: String, token: UUID, tool: String, arguments: Data,
                     onOutput: (@Sendable (String, Data) -> Void)?) async throws -> Data {
        let requestID = UUID()
        let payloadArguments = (try? JSONSerialization.jsonObject(with: arguments)) as? [String: Any] ?? [:]
        let request: [String: Any] = [
            "id": requestID.uuidString.lowercased(),
            "kind": "relayTool",
            "machine": machine,
            "tool": tool,
            "arguments": payloadArguments,
        ]
        // 同 DirectActionProxy：连接前登记，确保连接期间的 cancel 不丢失。
        inFlight[token] = (machine, requestID, -1)
        let fd: Int32
        do {
            fd = try await connect()
        } catch {
            inFlight.removeValue(forKey: token)
            throw error
        }
        openFDs.insert(fd)
        if var entry = inFlight[token] {
            entry.fd = fd
            inFlight[token] = entry
        }
        defer {
            inFlight.removeValue(forKey: token)
            closeFD(fd)
        }
        try await SocketLineIO.writeAsync(fd: fd, object: request)
        guard let line = await SocketLineIO.readLineAsync(fd: fd),
              let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            throw MachineSessionError.closed
        }
        guard object["ok"] as? Bool == true, object["approved"] as? Bool == true else {
            let message = object["message"] as? String ?? "远程工具未获批准"
            throw MachineSessionError.toolError(code: -32000, message: message)
        }
        return try await relay.call(machine: machine, token: token, tool: tool,
                                    arguments: arguments, onOutput: onOutput)
    }

    public func cancel(machine: String, token: UUID) async {
        guard let entry = inFlight[token] else { return }
        if let cancelFD = try? await connect() {
            openFDs.insert(cancelFD)
            let cancel: [String: Any] = [
                "cancel": entry.requestID.uuidString.lowercased(),
                "machine": entry.machine,
            ]
            try? await SocketLineIO.writeAsync(fd: cancelFD, object: cancel)
            closeFD(cancelFD)
        }
        await relay.cancel(machine: machine, token: token)
    }

    public func statuses(machines: [String]) async -> [MachineStatus] {
        await relay.statuses(machines: machines)
    }

    public func refresh(machines: [String]) async {
        await relay.refresh(machines: machines)
    }

    public func reapIdle() async {
        await relay.reapIdle()
    }

    public func shutdown() async {
        for entry in inFlight.values { closeFD(entry.fd) }
        inFlight.removeAll()
        for fd in openFDs { close(fd) }
        openFDs.removeAll()
        await relay.shutdown()
    }

    private func closeFD(_ fd: Int32) {
        if openFDs.remove(fd) != nil {
            close(fd)
        }
    }

    private func connect() async throws -> Int32 {
        let path = socketPath
        let fd = await SocketLineIO.runOnQueue { SocketLineIO.connect(path: path) }
        guard fd >= 0 else {
            throw MachineSessionError.toolError(
                code: -32000,
                message: "无法连接本机审批通道（会话可能已结束）")
        }
        return fd
    }
}

// MARK: - 错误与 IO

public enum DirectChannelError: Error, Equatable, Sendable {
    case socket(String)
}

extension DirectChannelError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .socket(let message): return message
        }
    }
}

/// 阻塞式 Unix socket 读写，统一放到专用串行队列，避免占用协作线程池。
private enum SocketLineIO {
    /// 并发队列：accept、每条连接的 read、connect/write 各自可能长时间阻塞，
    /// 不能共用串行队列（否则 accept 会堵死 connect/read）。
    private static let queue = DispatchQueue(label: "com.ada-vinci.direct-action-io",
                                             qos: .userInitiated,
                                             attributes: .concurrent)

    static func runOnQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    static func acceptAsync(fd: Int32) async -> Int32 {
        await runOnQueue { accept(fd, nil, nil) }
    }

    static func connect(path: String) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd); return -1
        }
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            bytes.withUnsafeBytes { source in
                destination.copyBytes(from: source.prefix(destination.count))
            }
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 {
            close(fd); return -1
        }
        var timeout = timeval(tv_sec: 3600, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                   socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    static func writeAsync(fd: Int32, object: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        let ok = await runOnQueue { writeAll(fd: fd, data: data + Data([0x0a])) }
        if !ok { throw MachineSessionError.closed }
    }

    static func readLineAsync(fd: Int32) async -> Data? {
        await runOnQueue { readLine(fd: fd) }
    }

    static func readLine(fd: Int32) -> Data? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = chunk.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return read(fd, base, raw.count)
            }
            if count <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<count])
            // 无换行字节流不得让缓冲无限增长：超限即按连接已关闭处理。
            if buffer.count > NDJSONLimits.maxLineBytes { return nil }
            if let newline = buffer.firstIndex(of: 0x0a) {
                return Data(buffer[..<newline])
            }
        }
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        var success = true
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else {
                success = false
                return
            }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if written <= 0 {
                    success = false
                    return
                }
                offset += written
            }
        }
        return success
    }
}
