import Foundation
import AdaProtocol

/// 本地 daemon 装配：relay 连接 + 机器路由 + 端口转发 + unix socket 服务。
///
/// 同一个 socket 上按 hello 行分派两类客户端：
/// - `{"type":"mcp"}`：AI 工具的 MCP (NDJSON) 会话，交给 LocalMCPServer；
/// - `{"type":"cli"}`：本地 CLI 的一次性命令，下一行是请求，回写一行响应。
///
/// 生命周期为一次性：stop() 之后不可再次 start()（注入的 RelayConnection
/// 已永久停止，run() 不会再重连）。start() 重复调用是幂等的。
public actor LocalDaemon {
    private let configURL: URL
    private var config: LocalFileConfig
    private let relay: RelayControlling
    private let router: MachineRouting
    private let forwards: ForwardManaging
    private let listener: UnixListener
    private let log = DaemonLog()
    private let housekeepingInterval: Duration
    private var reaper: Task<Void, Never>?
    private var relayTask: Task<Void, Never>?
    private var mcpConnections = 0
    private var running = false

    public init(config: LocalFileConfig, configURL: URL = LocalPaths.configURL,
                socketPath: String = LocalPaths.socketPath,
                relay: RelayControlling? = nil, router: MachineRouting? = nil,
                forwards: ForwardManaging? = nil,
                housekeepingInterval: Duration = .seconds(30)) {
        self.config = config
        self.configURL = configURL
        self.housekeepingInterval = housekeepingInterval
        let relay = relay ?? RelayConnection(
            relayURL: URL(string: config.relayURL)!, token: config.clientToken,
            machineTokenHashes: MachineTokenScope.hashes(config.machineTokens))
        self.relay = relay
        // 会话由 MCP ping 保活；reap 仅作长期空闲兜底，避免空闲一分钟就
        // 反复关闭/重建会话造成 attach/detach 抖动。
        self.router = router ?? MachineRouter(relay: relay, idleTimeout: .seconds(600))
        self.forwards = forwards ?? ForwardManager(opener: relay)
        self.listener = UnixListener(path: socketPath)
    }

    public func start() async throws {
        guard !running else { return }
        try LocalPaths.ensureSupportDirectory()
        do {
            try await forwards.start(config.forwards)
            try listener.start { [weak self] handle in
                Task { await self?.accept(handle) }
            }
        } catch {
            // 启动失败必须整体回滚：ForwardManager.start 逐条添加，中途失败时
            // 前面已就绪的监听还在，不能留给一个"半启动"的 daemon。
            await forwards.stop()
            listener.stop()
            throw error
        }
        running = true
        // relay 的初始状态是 .connecting：这里先 run 再 refresh，刷新期间
        // openExec 会等待连接就绪而不是把机器误判为 offline。
        relayTask = Task { await relay.run() }
        let interval = housekeepingInterval
        reaper = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self else { return }
                await self.housekeeping()
            }
        }
        let machines = config.machines
        Task { await router.refresh(machines: machines) }
        log.append("daemon 启动")
    }

    public func stop() async {
        guard running else { return }
        running = false
        reaper?.cancel()
        reaper = nil
        relayTask?.cancel()
        relayTask = nil
        listener.stop()
        await forwards.stop()
        await router.shutdown()
        await relay.stop()
        log.append("daemon 停止")
    }

    public func status() async -> RelayStatus { await relay.status() }

    /// 周期维护：协议 v1 没有机器上下线推送，必须主动刷新——已有会话
    /// 走 MCP ping 验活，无会话的机器做一次探测；随后回收长期空闲会话。
    private func housekeeping() async {
        if await relay.status().state == .connected {
            await router.refresh(machines: config.machines)
        }
        await router.reapIdle()
    }

    public nonisolated func logs() -> [String] { log.snapshot() }

    public func machineStatuses() async -> [MachineStatus] {
        await router.statuses(machines: config.machines)
    }

    public func refreshMachines() async {
        await router.refresh(machines: config.machines)
    }

    public func forwardsSnapshot() async -> [ForwardStatus] {
        await forwards.list()
    }

    public func addForward(_ cfg: ForwardConfig) async throws -> ForwardStatus {
        try await forwards.add(cfg)
        var updated = config
        updated.forwards.removeAll { $0.listenPort == cfg.listenPort }
        updated.forwards.append(cfg)
        do {
            try LocalConfigStore.save(updated, to: configURL)
        } catch {
            await forwards.remove(port: cfg.listenPort)
            throw error
        }
        config = updated
        guard let status = await forwards.list().first(where: { $0.listenPort == cfg.listenPort }) else {
            throw ForwardManagerError.invalidConfiguration
        }
        return status
    }

    public func removeForward(port: UInt16) async throws {
        let previous = config
        await forwards.remove(port: port)
        var updated = config
        updated.forwards.removeAll { $0.listenPort == port }
        do {
            try LocalConfigStore.save(updated, to: configURL)
        } catch {
            config = previous
            if let cfg = previous.forwards.first(where: { $0.listenPort == port }) {
                try? await forwards.add(cfg)
            }
            throw error
        }
        config = updated
    }

    // MARK: - socket 会话

    private func accept(_ handle: FileHandle) async {
        let connection = UnixConnection(handle: handle)
        do {
            guard let helloLine = try await connection.readLine(),
                  let hello = (try? JSONSerialization.jsonObject(with: helloLine)) as? [String: Any],
                  let type = hello["type"] as? String else {
                await connection.close()
                return
            }
            switch type {
            case "mcp":
                mcpConnections += 1
                log.append("MCP 客户端接入")
                let server = LocalMCPServer(
                    router: router,
                    allowedMachines: config.machines.isEmpty ? nil : Set(config.machines)
                ) { data in
                    try await connection.write(data)
                }
                // MCP 请求单行可能承载 file_write 的 base64 数据；上限与 agent 侧
                // 的 NDJSON 行上限（64 MiB）对齐，避免大文件写入被静默断连。
                await server.run { try await connection.readLine(maxLine: 64 << 20) }
                mcpConnections -= 1
                log.append("MCP 客户端断开")
            case "cli":
                guard let line = try await connection.readLine(),
                      let request = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      let command = request["command"] as? String else {
                    await connection.close()
                    return
                }
                let response = await handleCLI(command: command, request: request)
                try await connection.writeLine(response)
            default:
                break
            }
        } catch {
            log.append("socket 会话错误: \(error)")
        }
        await connection.close()
    }

    private func handleCLI(command: String, request: [String: Any]) async -> [String: Any] {
        switch command {
        case "status":
            let relayStatus = await relay.status()
            let forwardCount = await forwards.list().count
            return ["ok": true, "data": [
                "relay": relayStatus.state.rawValue,
                "error": relayStatus.lastError ?? "",
                "mcpClients": mcpConnections,
                "forwards": forwardCount,
            ]]
        case "machines":
            // relay 未连接时每台机器的探测都会等满 RelayConnection 的
            // waitConnected 超时（~10s/台），CLI 会长时间阻塞；此时直接
            // 返回缓存的 statuses，连接就绪后再实时刷新。
            if await relay.status().state == .connected {
                await router.refresh(machines: config.machines)
            }
            let statuses = await router.statuses(machines: config.machines)
            return ["ok": true, "data": statuses.map { status -> [String: Any] in
                ["name": status.name, "state": status.state.rawValue, "channels": status.channels]
            }]
        case "forward.list":
            let statuses = await forwards.list()
            return ["ok": true, "data": statuses.map { status -> [String: Any] in
                ["listenPort": Int(status.listenPort), "machine": status.machine,
                 "dialAddr": status.dialAddr, "activeConnections": status.activeConnections]
            }]
        case "forward.add":
            do {
                guard let port = (request["listenPort"] as? NSNumber)?.uint16Value,
                      let machine = request["machine"] as? String,
                      let remotePort = (request["remotePort"] as? NSNumber)?.uint16Value,
                      port > 0, remotePort > 0, !machine.isEmpty else {
                    return ["ok": false, "error": "参数非法"]
                }
                let cfg = ForwardConfig(listenPort: port, machine: machine,
                                        dialAddr: "127.0.0.1:\(remotePort)")
                let status = try await addForward(cfg)
                return ["ok": true, "data": ["listenPort": Int(status.listenPort)]]
            } catch {
                return ["ok": false, "error": "\(error)"]
            }
        case "forward.remove":
            guard let port = (request["listenPort"] as? NSNumber)?.uint16Value else {
                return ["ok": false, "error": "参数非法"]
            }
            do {
                try await removeForward(port: port)
                return ["ok": true]
            } catch {
                return ["ok": false, "error": "\(error)"]
            }
        default:
            return ["ok": false, "error": "未知命令 \(command)"]
        }
    }
}

/// daemon 内存日志：有界环形缓冲，socket 回调与 CLI 读取可能并发，加锁保护。
public final class DaemonLog: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var items: [String] = []

    public init(capacity: Int = 1000) {
        self.capacity = max(1, capacity)
    }

    public func append(_ line: String) {
        lock.lock()
        items.append(line)
        if items.count > capacity { items.removeFirst(items.count - capacity) }
        lock.unlock()
    }

    public func snapshot() -> [String] {
        lock.lock()
        let copy = items
        lock.unlock()
        return copy
    }
}
