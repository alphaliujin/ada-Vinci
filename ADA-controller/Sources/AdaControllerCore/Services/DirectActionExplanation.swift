// DirectActionExplanation.swift
// 直连审批的中文解释：把工具名与冻结参数转成一句「这次操作会做什么」，
// 帮助用户在不读 JSON 的情况下判断是否允许。
//
// 约定：
// - 纯展示文案，不参与执行；未知工具或非法参数回退为工具名，绝不抛错；
// - 超长命令/路径/文本按固定上限截断，避免审批窗口被刷屏；
// - 命令中的换行折叠为「⏎」，解释保持单段可读。

import Foundation

public enum DirectActionExplanation {

    /// 生成一句中文解释；`argumentsJSON` 解析失败时仍返回可读回退。
    public static func explain(tool: String, argumentsJSON: String) -> String {
        let object = parse(argumentsJSON)
        switch tool {
        case "exec":
            guard let command = object?["command"] as? String, !command.isEmpty else {
                return fallback(tool: tool)
            }
            var text = "在主机上执行 shell 命令：\(short(command))"
            if let cwd = object?["cwd"] as? String, !cwd.isEmpty {
                text += "（工作目录：\(short(cwd, limit: 60))）"
            }
            return text
        case "file_read":
            return "读取文件内容：\(path(object))"
        case "file_write":
            return "写入文件：\(path(object))（覆盖或新建）"
        case "file_edit":
            guard let old = object?["oldText"] as? String,
                  let new = object?["newText"] as? String else {
                return "编辑文件：\(path(object))"
            }
            return "编辑文件：\(path(object))，把「\(short(old, limit: 40))」"
                + "替换为「\(short(new, limit: 40))」"
        case "file_list":
            return "列出目录内容（仅一层）：\(path(object))"
        case "file_stat":
            return "查看文件信息：\(path(object))"
        case "file_delete":
            return "删除文件或空目录：\(path(object))（不可恢复）"
        case "process_list":
            return "列出主机上的进程（PID、名称、CPU、内存）"
        case "process_kill":
            let pid = object?["pid"].map { "\($0)" } ?? "未知"
            return "结束进程：PID \(pid)（仅该进程，不含子进程树）"
        case "system_info":
            return "获取系统信息（系统、架构、内核等）"
        case "system_keep_awake":
            switch object?["action"] as? String {
            case "on":
                let duration = (object?["durationSec"] as? NSNumber)?.intValue ?? 1800
                return "保持 Windows 主机唤醒并防止自动锁屏（\(duration) 秒，仅 Windows agent 支持）"
            case "off":
                return "停止保持 Windows 主机唤醒"
            case "wake":
                return "唤醒 Windows 主机显示器"
            case "status":
                return "查询 Windows 主机保持唤醒状态"
            default:
                return "保持 Windows 主机唤醒（仅 Windows agent 支持）"
            }
        default:
            return fallback(tool: tool)
        }
    }

    // MARK: - 私有实现

    private static func parse(_ json: String) -> [String: Any]? {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any] else {
            return nil
        }
        return dictionary
    }

    private static func path(_ object: [String: Any]?) -> String {
        guard let path = object?["path"] as? String, !path.isEmpty else {
            return "（未提供路径）"
        }
        return short(path)
    }

    private static func fallback(tool: String) -> String {
        "调用工具：\(tool)（详情见下方参数）"
    }

    /// 截断并折叠换行；上限默认 120 字符。
    private static func short(_ value: String, limit: Int = 120) -> String {
        let collapsed = value.replacingOccurrences(of: "\n", with: " ⏎ ")
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }
}
