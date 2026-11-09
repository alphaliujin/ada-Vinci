import Foundation

public final class LogQueue: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var items: [String] = []

    public init(capacity: Int = 1000) {
        self.capacity = max(1, capacity)
    }

    public func append(_ line: String) {
        lock.lock()
        items.append(line)
        if items.count > capacity {
            items.removeFirst(items.count - capacity)
        }
        lock.unlock()
    }

    public func snapshot() -> [String] {
        lock.lock()
        let copy = items
        lock.unlock()
        return copy
    }
}
