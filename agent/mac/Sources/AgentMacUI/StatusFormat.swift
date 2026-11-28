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

    /// 与 Go 端 `FormatBytes` 完全一致：B 不带小数；KiB 起按 1024 进制保留 1 位小数。
    public static func bytes(_ value: Int64) -> String {
        if value <= 0 { return "0 B" }
        if value < 1024 { return "\(value) B" }
        var amount = Double(value)
        var unit = byteUnits[0]
        for index in byteUnits.indices {
            amount /= 1024
            unit = byteUnits[index]
            if amount < 1024 || index == byteUnits.count - 1 { break }
        }
        return "\(String(format: "%.1f", amount)) \(unit)"
    }

    /// `HH:mm:ss`（24 小时制），与 Go 端 `15:04:05` 一致。
    public static func logTime(_ date: Date, timeZone: TimeZone = .current) -> String {
        timeFormatterLock.lock()
        defer { timeFormatterLock.unlock() }
        timeFormatter.timeZone = timeZone
        return timeFormatter.string(from: date)
    }

    /// 单条日志行：`HH:mm:ss  文本`；warn/error 在时间后插入级别标签。
    public static func logLine(_ entry: LogEntry, timeZone: TimeZone = .current) -> String {
        let time = logTime(entry.date, timeZone: timeZone)
        switch entry.level {
        case .info: return "\(time)  \(entry.text)"
        case .warn: return "\(time)  警告  \(entry.text)"
        case .error: return "\(time)  错误  \(entry.text)"
        }
    }

    private static let byteUnits = ["KiB", "MiB", "GiB", "TiB", "PiB", "EiB"]

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private static let timeFormatterLock = NSLock()
}
