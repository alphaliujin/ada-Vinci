import Foundation

/// AdaLocal 对 AI 工具暴露的工具目录：与 protocol.md §10.1 同名同参数，
/// 每个工具增加必填首参数 `machine`（§10.2），由 server 剥离后按机器路由。
public enum ToolCatalog {
    public struct ToolDef: Sendable {
        public let name: String
        public let description: String
        public let schemaJSON: String

        init(name: String, description: String, schemaJSON: String) {
            self.name = name
            self.description = description
            self.schemaJSON = schemaJSON
        }
    }

    public static let tools: [ToolDef] = [
        .init(name: "exec", description: "执行命令（shell 语义，流式输出）",
              schemaJSON: #"{"type":"object","required":["machine","command"],"properties":{"machine":{"type":"string"},"command":{"type":"string"},"args":{"type":"array","items":{"type":"string"}},"cwd":{"type":"string"},"env":{"type":"object"},"timeoutMs":{"type":"integer"},"encoding":{"type":"string","enum":["gbk","utf8"],"description":"仅 Windows agent 使用"}}}"#),
        .init(name: "file_read", description: "读文件（分页，base64）",
              schemaJSON: #"{"type":"object","required":["machine","path"],"properties":{"machine":{"type":"string"},"path":{"type":"string"},"offset":{"type":"integer","default":0},"limit":{"type":"integer","default":262144}}}"#),
        .init(name: "file_write", description: "写文件（base64）",
              schemaJSON: #"{"type":"object","required":["machine","path","data"],"properties":{"machine":{"type":"string"},"path":{"type":"string"},"data":{"type":"string"},"mode":{"type":"integer","default":420}}}"#),
        .init(name: "file_edit", description: "编辑文件（oldText 唯一匹配替换）",
              schemaJSON: #"{"type":"object","required":["machine","path","oldText","newText"],"properties":{"machine":{"type":"string"},"path":{"type":"string"},"oldText":{"type":"string"},"newText":{"type":"string"}}}"#),
        .init(name: "file_list", description: "列目录（单层非递归）",
              schemaJSON: #"{"type":"object","required":["machine","path"],"properties":{"machine":{"type":"string"},"path":{"type":"string"}}}"#),
        .init(name: "file_stat", description: "文件元信息",
              schemaJSON: #"{"type":"object","required":["machine","path"],"properties":{"machine":{"type":"string"},"path":{"type":"string"}}}"#),
        .init(name: "file_delete", description: "删除文件/空目录",
              schemaJSON: #"{"type":"object","required":["machine","path"],"properties":{"machine":{"type":"string"},"path":{"type":"string"}}}"#),
        .init(name: "process_list", description: "进程列表（pid/name/cpu%/RSS）",
              schemaJSON: #"{"type":"object","required":["machine"],"properties":{"machine":{"type":"string"}}}"#),
        .init(name: "process_kill", description: "结束进程（单 PID，非树）",
              schemaJSON: #"{"type":"object","required":["machine","pid"],"properties":{"machine":{"type":"string"},"pid":{"type":"integer"}}}"#),
        .init(name: "system_info", description: "系统信息",
              schemaJSON: #"{"type":"object","required":["machine"],"properties":{"machine":{"type":"string"}}}"#),
        .init(name: "system_keep_awake", description: "保持 Windows 唤醒并防止自动锁屏（仅 Windows agent 支持）",
              schemaJSON: #"{"type":"object","required":["machine","action"],"properties":{"machine":{"type":"string"},"action":{"type":"string","enum":["on","off","status","wake"]},"durationSec":{"type":"integer","minimum":1,"maximum":86400,"default":1800}}}"#),
    ]
}
