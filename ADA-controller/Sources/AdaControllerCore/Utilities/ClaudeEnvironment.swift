// ClaudeEnvironment.swift
// claude 子进程环境变量的清理。
//
// 从当前进程继承环境时，必须剔除「嵌套 Claude 会话」相关变量
// （CLAUDECODE、CLAUDE_CODE_*），否则 CLI 会误以为自己运行在另一个
// Claude Code 会话内部而改变行为。其余变量（PATH、认证相关等）原样保留。
//
// 设计文档 §6.5「环境」：继承 ProcessInfo.environment，剔除嵌套会话变量，
// 再叠加用户配置的 environment —— 叠加发生在调用方，本类型只负责剔除，
// 不合并任何覆盖值。

import Foundation

/// 环境变量清理规则。
public enum ClaudeEnvironment {
    /// 嵌套 Claude 会话导出的精确键名。
    private static let nestedSessionKey = "CLAUDECODE"
    /// 嵌套 Claude 会话导出的键名前缀。
    private static let nestedSessionPrefix = "CLAUDE_CODE_"

    /// 返回剔除嵌套会话变量后的新字典；入参保持不变。
    ///
    /// - 键名等于 `CLAUDECODE` 或带 `CLAUDE_CODE_` 前缀的条目被丢弃；
    /// - 其余条目（包括空值、大小写不同的相似键名）原样保留。
    public static func sanitized(_ environment: [String: String]) -> [String: String] {
        environment.filter { key, _ in
            key != nestedSessionKey && !key.hasPrefix(nestedSessionPrefix)
        }
    }
}
