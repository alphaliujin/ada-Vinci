import Foundation
import AdaLocalCore

public enum LocalFormat {
    public static func relay(_ state: RelayState) -> String {
        switch state {
        case .connecting: "连接中"
        case .connected: "已连接"
        case .reconnecting: "重连中"
        case .failed: "失败"
        case .stopped: "已停止"
        }
    }

    public static func machineState(_ state: OnlineState) -> String {
        switch state {
        case .online: "在线"
        case .offline: "离线"
        case .unknown: "未知"
        }
    }

    public static func forward(_ status: ForwardStatus) -> String {
        "\(status.listenPort) → \(status.machine) \(status.dialAddr)（\(status.activeConnections)）"
    }
}
