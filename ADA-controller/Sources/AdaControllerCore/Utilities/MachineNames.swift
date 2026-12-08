// MachineNames.swift
// 机器名清单的规范化：去首尾空白、丢弃空项、按首次出现顺序去重。
//
// 会话绑定、启动参数与系统提示都依赖同一规则；集中在此避免三处实现漂移。
// 只做格式规范化，不校验名称是否存在于全局配置（绑定是会话级快照）。

import Foundation

/// 机器名列表的纯函数工具。
public enum MachineNames {
    /// 返回规范化后的机器名，保持首次出现的顺序。
    public static func normalized(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.compactMap { raw in
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name).inserted else { return nil }
            return name
        }
    }
}
