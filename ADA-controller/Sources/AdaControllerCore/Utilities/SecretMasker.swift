// SecretMasker.swift
// 日志与界面回显的全局密钥掩码。
//
// 职责（设计文档 §6.8 / §7）：把文本中疑似密钥的内容统一替换为
// 「<已掩码>」，避免 token 泄漏到日志、错误弹窗或界面回显：
// - 32 位及以上的 [A-Za-z0-9+/=_-] 连续串（API Key、base64、十六进制等）；
// - Bearer 授权头的令牌部分（Bearer 大小写不敏感）。
//
// 设计要点：
// - 点号不在匹配字符类中，因此 relay.zaowu.team 这类主机名保持原样；
// - 中文与普通文本、短单词不受影响；
// - 正则均为字面量模式，用 try? 构造：万一编译失败（实际不会发生），
//   原样返回文本，宁可不掩码也不崩溃或误删内容。

import Foundation

/// 全局密钥掩码。
public enum SecretMasker {
    /// 掩码占位符。
    public static let placeholder = "<已掩码>"

    /// 掩码文本：先处理 Bearer 头（避免长令牌被长串规则先行拆分），
    /// 再掩码所有 32 位及以上的疑似密钥长串。
    public static func mask(_ text: String) -> String {
        var result = text
        if let rule = bearerRule {
            result = replace(rule, in: result, template: "Bearer \(placeholder)")
        }
        if let rule = longRunRule {
            result = replace(rule, in: result, template: placeholder)
        }
        return result
    }

    // MARK: - 私有实现

    /// 32 位及以上的 [A-Za-z0-9+/=_-] 连续串（点号不在类中，保护主机名）。
    private static let longRunRule: NSRegularExpression? = {
        try? NSRegularExpression(pattern: "[A-Za-z0-9+/=_-]{32,}")
    }()

    /// Bearer 授权头：\b 防止把 XBearer 之类的单词误判为头部；
    /// 令牌按 RFC 6750 的 b64token 字符集匹配（字母、数字与 . _ ~ + / = -）。
    private static let bearerRule: NSRegularExpression? = {
        try? NSRegularExpression(pattern: "\\bBearer\\s+[A-Za-z0-9._~+/=-]+",
                                 options: [.caseInsensitive])
    }()

    /// 用模板替换文本中全部匹配项。
    private static func replace(_ regex: NSRegularExpression, in text: String,
                                template: String) -> String {
        regex.stringByReplacingMatches(in: text,
                                       range: NSRange(text.startIndex..., in: text),
                                       withTemplate: template)
    }
}
