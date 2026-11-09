import Foundation
import AgentMac

public enum StatusFormat {
    public static func relayText(_ state: RelayState) -> String {
        switch state {
        case .connecting: "连接中"
        case .connected: "已连接"
        case .reconnecting: "重连中"
        case .stopped: "已停止"
        }
    }

    public static func attachedText(_ count: Int) -> String {
        count > 0 ? "已接入（\(count)）" : "未接入"
    }

    public static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .binary)
    }
}
