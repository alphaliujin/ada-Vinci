import Foundation

/// POSIX shell 单引号转义：单引号内部除 `'` 外无特殊字符，
/// `'` 用 `'\''` 拼接（结束单引号、转义单引号、重新开启）。
public func shellQuote(_ s: String) -> String {
    if s.isEmpty { return "''" }
    return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

public func buildCommandLine(_ command: String, args: [String]) -> String {
    ([command] + args.map(shellQuote)).joined(separator: " ")
}
