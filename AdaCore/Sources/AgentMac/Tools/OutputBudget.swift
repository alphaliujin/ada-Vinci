import Foundation

/// 输出预算：stdout/stderr 共享同一份 16 MiB 额度。
/// 一旦超限，后续所有输出都被丢弃并置 `truncated`。
public actor OutputBudget {
    private var remaining: Int
    public private(set) var truncated = false
    public init(limit: Int) { remaining = limit }

    /// 返回本次允许发送的字节数（0 表示已截断）。
    public func take(_ count: Int) -> Int {
        if truncated || remaining <= 0 {
            truncated = true
            return 0
        }
        if count <= remaining {
            remaining -= count
            return count
        }
        let send = remaining
        remaining = 0
        truncated = true
        return send
    }
}
