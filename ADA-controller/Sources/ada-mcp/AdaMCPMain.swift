// AdaMCPMain.swift
// ada-mcp helper 可执行文件入口。
//
// 职责：随 App 分发的 stdio MCP server（位于 Contents/Helpers/ada-mcp）。
// 骨架阶段仅向 stderr 输出版本号，验证 helper 目标可编译并正确嵌入 App 包；
// Task 7 将在此实现 MCP server 主循环（--config <path>，stdout 仅输出 NDJSON，
// 日志与错误一律走 stderr）。

import Foundation
import AdaControllerCore

/// ada-mcp 命令行入口（占位实现）。
@main
struct AdaMCPMain {
    static func main() {
        let banner = "ada-mcp \(AdaControllerVersion.value)\n"
        FileHandle.standardError.write(Data(banner.utf8))
    }
}
