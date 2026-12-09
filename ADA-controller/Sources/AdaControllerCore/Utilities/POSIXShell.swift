// POSIXShell.swift
// POSIX sh 单引号转义（与 internal/execengine 的 shellQuote 同规则）。

import Foundation

public enum POSIXShell {
    /// 每个参数一律用单引号包裹；空串亦然；内部单引号按 POSIX 惯用法切段。
    public static func quote(_ value: String) -> String {
        if value.isEmpty { return "''" }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
