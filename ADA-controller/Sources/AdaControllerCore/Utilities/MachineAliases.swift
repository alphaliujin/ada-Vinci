// MachineAliases.swift
// 被控机器别名的规范化与校验（控制端本地与 relay 共用同一约束）。

import Foundation

public enum MachineAliases {
    public static let maxLength = 64

    /// 去首尾空白；空串视为未设置（nil）。
    public static func normalized(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// 新别名校验；返回中文错误文案，nil 表示合法。
    public static func validationError(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return "别名不能为空" }
        if value.count > maxLength { return "别名不能超过 \(maxLength) 个字符" }
        if containsForbiddenCharacter(value) { return "别名不能包含控制字符或换行" }
        return nil
    }

    public static func containsForbiddenCharacter(_ value: String) -> Bool {
        for scalar in value.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator:
                return true
            default:
                continue
            }
        }
        return false
    }
}
