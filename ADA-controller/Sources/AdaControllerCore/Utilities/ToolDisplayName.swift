// ToolDisplayName.swift
// 界面与日志共用的展示文案：工具中文名与轮次结果摘要。

import Foundation

public enum ToolDisplayName {
    public static func zh(_ raw: String) -> String {
        let short = raw.hasPrefix("mcp__ada__")
            ? String(raw.dropFirst("mcp__ada__".count))
            : raw
        switch short {
        // ada 远端工具
        case "exec": return "执行命令"
        case "file_read": return "读取文件"
        case "file_write": return "写入文件"
        case "file_edit": return "编辑文件"
        case "file_list": return "列出目录"
        case "file_stat": return "文件信息"
        case "file_delete": return "删除文件"
        case "process_list": return "进程列表"
        case "process_kill": return "结束进程"
        case "system_info": return "系统信息"
        case "system_keep_awake": return "保持唤醒"
        // Claude 本机常用工具
        case "Bash": return "终端命令"
        case "BashOutput": return "命令输出"
        case "KillShell": return "结束命令"
        case "Read": return "读取文件"
        case "Write": return "写入文件"
        case "Edit": return "编辑文件"
        case "MultiEdit": return "批量编辑"
        case "Glob": return "查找文件"
        case "Grep": return "搜索内容"
        case "WebFetch": return "抓取网页"
        case "WebSearch": return "网页搜索"
        case "Task": return "子任务"
        case "TodoWrite": return "任务清单"
        case "NotebookEdit": return "编辑笔记本"
        case "Skill": return "技能"
        case "SlashCommand": return "斜杠命令"
        default: return short
        }
    }
}

public enum ResultSummaryDisplay {
    public static func zh(_ summary: String) -> String {
        switch summary {
        case "success": return "完成"
        case "error_during_execution": return "执行过程中出错"
        case "error_max_turns": return "达到最大轮次限制"
        case "error_max_budget_usd": return "超出预算上限"
        case "error_max_structured_output_retries": return "结构化输出重试次数超限"
        default: return summary
        }
    }
}
