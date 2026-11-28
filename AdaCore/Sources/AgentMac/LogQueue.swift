import Foundation

public enum LogLevel: Int, Sendable, Equatable {
    case info, warn, error
}

public struct LogEntry: Sendable, Equatable {
    public let date: Date
    public let level: LogLevel
    public let text: String

    public init(date: Date, level: LogLevel, text: String) {
        self.date = date
        self.level = level
        self.text = text
    }
}

public final class LogQueue: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var items: [LogEntry] = []

    public init(capacity: Int = 1000) {
        self.capacity = max(1, capacity)
    }

    /// Info 级别的便捷入口。
    public func append(_ line: String) {
        append(level: .info, line)
    }

    public func append(level: LogLevel, _ line: String) {
        lock.lock()
        items.append(LogEntry(date: Date(), level: level, text: line))
        if items.count > capacity {
            items.removeFirst(items.count - capacity)
        }
        lock.unlock()
    }

    public func snapshot() -> [LogEntry] {
        lock.lock()
        let copy = items
        lock.unlock()
        return copy
    }
}
