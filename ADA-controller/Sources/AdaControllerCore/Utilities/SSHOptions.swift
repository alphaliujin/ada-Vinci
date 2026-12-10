// SSHOptions.swift
// ssh `-o Key=Value` 参数的取值渲染。
//
// ssh 把 `-o` 的实参当作一行 ssh_config 解析：未加引号的空白会把值截断
// （例如应用数据目录 ~/Library/Application Support/...），导致
// UserKnownHostsFile 指向不存在的路径、严格主机密钥检查必然失败。

import Foundation

public enum SSHOptions {
    /// 按 ssh_config 语法渲染一个值：含空白、引号或反斜杠时加双引号并转义。
    public static func value(_ raw: String) -> String {
        let needsQuoting = raw.contains { character in
            character == " " || character == "\t" || character == "\"" || character == "\\"
        }
        guard needsQuoting else { return raw }
        let escaped = raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    /// 渲染完整的 `Key=Value` 实参。
    public static func option(_ key: String, _ raw: String) -> String {
        "\(key)=\(value(raw))"
    }
}
