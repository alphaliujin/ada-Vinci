// RelayMonitorService.swift
// relay 监控服务：装配 RelayConnection + MachineRouter，周期性发布 MonitorSnapshot。
//
// 设计要点：
// - 服务不引用 UI：界面通过 snapshots() 返回的 AsyncStream 消费快照；
// - 快照流在 init 时创建并使用 .bufferingNewest(1) 缓冲，晚订阅的消费者
//   也能立即拿到最近一次快照，而不是等到下一个刷新周期；
// - 协议 v1 没有机器上下线推送，必须主动轮询：仅当 relay 处于 .connected
//   时才调用 router.refresh（断线期间每台机器的探测都会等满 waitConnected
//   超时，既慢又没有意义，与 AdaLocal daemon 的 housekeeping 策略一致）；
// - 生命周期：start() 幂等；stop() 幂等且终止快照流。流是一次性的，
//   stop() 之后不可再 start()——配置变化（relay URL / token / 机器清单）时
//   应重建新的服务实例。

import Foundation
import AdaTransport

public actor RelayMonitorService {
    /// 监控服务所需的 relay 连接参数。
    /// 机器清单同时决定快照中 machines 的顺序与刷新范围。
    public struct Configuration: Equatable, Sendable {
        public var relayURL: URL
        public var token: String
        public var machines: [String]
        public var machineTokenHashes: [String]

        public init(relayURL: URL, token: String, machines: [String],
                    machineTokenHashes: [String] = []) {
            self.relayURL = relayURL
            self.token = token
            self.machines = machines
            self.machineTokenHashes = machineTokenHashes
        }
    }

    private let configuration: Configuration
    private let relay: RelayControlling
    private let router: MachineRouting
    /// nil 表示关闭自动发现（既有测试与不需要发现的调用方不发起网络请求）。
    private let discovery: MachineDiscovering?
    private let refreshInterval: Duration
    /// 流量统计：默认 relay 的拨号器用 CountingTransport 包装 WSTransport 并写入；
    /// 注入假 relay 时没有写入方，快照流量恒为 0。
    private let traffic: TrafficStats

    private let stream: AsyncStream<MonitorSnapshot>
    private let continuation: AsyncStream<MonitorSnapshot>.Continuation

    private var relayTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var running = false
    /// stop() 后禁止再次 start()：快照流已 finish，重启没有意义。
    private var stopped = false
    /// 最近一次成功的发现结果；失败时保留，避免列表闪空。
    private var lastDiscovered: [DiscoveredMachine] = []
    /// 最近一次发现失败的可读错误；成功后置 nil。
    private var discoveryError: String?

    /// - Parameters:
    ///   - configuration: relay 地址、token 与机器清单；
    ///   - relay: 可注入的连接实现；为 nil 时用配置构造真实 RelayConnection；
    ///   - router: 可注入的路由实现；为 nil 时基于上面的 relay 构造 MachineRouter；
    ///   - discovery: 发现实现；nil 表示关闭自动发现（生产由 AppState 注入）；
    ///   - refreshInterval: 周期刷新间隔，默认 15 秒。
    public init(configuration: Configuration,
                relay: RelayControlling? = nil,
                router: MachineRouting? = nil,
                discovery: MachineDiscovering? = nil,
                refreshInterval: Duration = .seconds(15)) {
        self.configuration = configuration
        self.refreshInterval = refreshInterval
        self.discovery = discovery

        let stats = TrafficStats()
        self.traffic = stats

        let resolvedRelay: RelayControlling
        if let relay {
            // 注入实现（测试或外部复用）：流量计数保持为 0。
            resolvedRelay = relay
        } else {
            // 每条新连接的传输都包一层 CountingTransport，持续累计上下行字节数；
            // WSTransport 初始化不抛错，因此拨号器本身也不会失败。
            let dialer: Handshake.Dialer = { url, headers in
                CountingTransport(WSTransport(url: url, headers: headers), stats: stats)
            }
            resolvedRelay = RelayConnection(relayURL: configuration.relayURL,
                                            token: configuration.token,
                                            clientType: "controller",
                                            machineTokenHashes: configuration.machineTokenHashes,
                                            dialer: dialer)
        }
        self.relay = resolvedRelay

        // 会话由周期 refresh 中的 MCP ping 保活；idleTimeout 取 10 分钟，
        // 只做长期空闲兜底，避免频繁关闭/重建会话造成在线状态抖动。
        self.router = router ?? MachineRouter(relay: resolvedRelay, idleTimeout: .seconds(600))

        let (stream, continuation) = AsyncStream<MonitorSnapshot>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        self.stream = stream
        self.continuation = continuation
    }

    /// 快照流。在 init 时创建并以 .bufferingNewest(1) 缓冲，
    /// 晚订阅的 UI 消费者仍能立即读到最近一次快照。
    /// AsyncStream 为单消费者顺序语义，本服务按一个 UI 消费者设计。
    public nonisolated func snapshots() -> AsyncStream<MonitorSnapshot> {
        stream
    }

    /// 启动监控：幂等。
    /// 先发布一条即时快照（此时 relay 通常仍在 connecting），
    /// 再启动 relay.run() 与周期刷新循环。
    public func start() async {
        guard !running, !stopped else { return }
        running = true
        await publish()

        // actor 可重入：publish() 内部有 await，stop() 可能在此期间插队执行
        // （置 stopped 并终止流）。此时不得再启动后台任务，否则会留下
        // 无人取消的 relay.run()/刷新循环。
        guard !stopped else {
            running = false
            return
        }

        relayTask = Task { await relay.run() }

        let interval = refreshInterval
        refreshTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                // 每轮：relay 已连接则刷新机器 → 回收空闲会话 → 发布快照。
                await self.refreshRound()
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    // 取消（stop() 或任务被撤销）：结束循环。
                    return
                }
            }
        }
    }

    /// 停止监控：幂等，且停止后不可复用（快照流已终止）。
    /// 顺序：取消后台任务 → 终止快照流 → 关闭 router 会话 → 关闭 relay。
    /// 即使 start() 从未执行也会完成清理（关闭注入的 router/relay 并结束流），
    /// 保证资源释放不依赖调用顺序。
    public func stop() async {
        guard !stopped else { return }
        stopped = true
        running = false
        relayTask?.cancel()
        relayTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        continuation.finish()
        await router.shutdown()
        await relay.stop()
    }

    /// 手动刷新：立即做一次发现与探测并发布新快照（供界面「刷新」按钮使用）。
    /// 与周期循环不同，这里不检查 relay 是否已连接：手动刷新由用户显式触发，
    /// 失败会被 router 记录为 unknown 状态并体现在快照中。
    public func refreshNow() async {
        await refreshDiscovery()
        await router.refresh(machines: configuration.machines)
        await publish()
    }

    // MARK: - 内部

    /// 一轮周期任务：relay 已连接时先发现、再刷新机器状态，回收空闲会话，然后发布快照。
    /// relay 状态变化（如重连成功）无需额外通知：下一轮发布会自然带上新状态。
    private func refreshRound() async {
        if await relay.status().state == .connected {
            await refreshDiscovery()
            await router.refresh(machines: configuration.machines)
        }
        await router.reapIdle()
        await publish()
    }

    /// 拉取一次发现清单。失败保留上一次成功结果并记录可读错误；
    /// discovery 为 nil（未启用）时直接返回。
    private func refreshDiscovery() async {
        guard let discovery else { return }
        do {
            lastDiscovered = try await discovery.discoverMachines()
            discoveryError = nil
        } catch {
            discoveryError = error.localizedDescription
        }
    }

    /// 合并手工配置机器与自动发现结果：
    /// 配置顺序在前（命中发现的置为 online），仅发现项按名字排序追加在后。
    private func mergedMachines(statuses: [MachineStatus]) -> [MachineStatus] {
        let configured = configuration.machines
        var discovered: [String: DiscoveredMachine] = [:]
        for m in lastDiscovered { discovered[m.routeName] = m } // 容忍重复键，后者覆盖
        var statusByName: [String: MachineStatus] = [:]
        for s in statuses { statusByName[s.name] = s }

        var out: [MachineStatus] = []
        for name in configured {
            if let match = discovered[name] {
                out.append(MachineStatus(name: name, state: .online, channels: 0,
                                         displayName: Self.displayName(for: match, routeName: name)))
            } else {
                out.append(statusByName[name] ?? MachineStatus(name: name, state: .unknown, channels: 0))
            }
        }
        let extra = lastDiscovered.map(\.routeName).filter { !configured.contains($0) }.sorted()
        out += extra.map { name in
            MachineStatus(name: name, state: .online, channels: 0,
                          displayName: Self.displayName(for: discovered[name], routeName: name))
        }
        return out
    }

    /// 展示名：优先 relay 侧别名，其次与 relay 仪表盘一致的 identity；
    /// 与路由键相同或为空时不额外覆盖。
    private static func displayName(for machine: DiscoveredMachine?,
                                    routeName: String) -> String? {
        guard let machine else { return nil }
        if !machine.alias.isEmpty { return machine.alias }
        let identity = machine.identity
        guard !identity.isEmpty, identity != routeName else { return nil }
        return identity
    }

    /// 汇总 relay 状态、机器状态与累计流量，向快照流投递一条新快照。
    /// 流已终止时 yield 是空操作，因此 stop() 与在途任务竞态也不会出错。
    private func publish() async {
        let relayStatus = await relay.status()
        let statuses = await router.statuses(machines: configuration.machines)
        let machines = mergedMachines(statuses: statuses)
        let (bytesIn, bytesOut) = await traffic.snapshot()
        continuation.yield(MonitorSnapshot(relay: relayStatus,
                                           machines: machines,
                                           discoveredNames: Set(lastDiscovered.map(\.routeName)),
                                           discoveryError: discoveryError,
                                           bytesIn: bytesIn,
                                           bytesOut: bytesOut,
                                           updatedAt: Date()))
    }
}
