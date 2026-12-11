// MonitorModels.swift
// 监控快照模型：UI 订阅的单一数据源。
//
// 说明：RelayState / RelayStatus 定义在 RelayConnection.swift，
// OnlineState / MachineStatus 定义在 MachineRouter.swift（均自 AdaLocal 原样复制，
// 分别是两处协议/连接逻辑的一部分）。本文件不重复定义它们，只把监控所需的
// relay 状态、机器状态与流量计数组合成一条快照。
//
// 协议 v1 没有状态推送，数据只在周期刷新时更新，因此快照自带 updatedAt，
// 由 UI 据此判断新鲜度（而不是在 MachineStatus 上加 lastChecked 字段）。

import Foundation

/// 一次监控快照。
/// - relay：relay 连接状态与最近错误；
/// - machines：按配置机器清单顺序排列的在线状态；
/// - bytesIn/bytesOut：RelayConnection 传输层累计的上下行字节数
///   （注入假 relay 时为 0）；
/// - updatedAt：快照生成时间，用于 UI 展示「多久前更新」。
public struct MonitorSnapshot: Sendable, Equatable {
    public var relay: RelayStatus
    public var machines: [MachineStatus]
    /// 最近一次成功发现命中的机器名（含与配置重名的项）；用于界面「自动」标签。
    public var discoveredNames: Set<String>
    /// 最近一次发现失败的可读错误；成功后为 nil。
    public var discoveryError: String?
    public var bytesIn: Int64
    public var bytesOut: Int64
    public var updatedAt: Date

    public init(relay: RelayStatus, machines: [MachineStatus],
                discoveredNames: Set<String> = [], discoveryError: String? = nil,
                bytesIn: Int64, bytesOut: Int64, updatedAt: Date) {
        self.relay = relay
        self.machines = machines
        self.discoveredNames = discoveredNames
        self.discoveryError = discoveryError
        self.bytesIn = bytesIn
        self.bytesOut = bytesOut
        self.updatedAt = updatedAt
    }
}
