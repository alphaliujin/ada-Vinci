// SessionLogMarkdown.swift
// 会话日志分片（session-*.md）的 Markdown 格式化。
//
// 日志只记录界面默认展示的内容，与界面保持一致：
// - 用户消息、助手正文、系统消息、轮次结束摘要正常记录；
// - 思考过程默认折叠不展示，不记录（entry 返回 nil）；
// - 工具调用只记录卡片可见的工具名、目标机器与摘要行，不记录展开详情里的
//   完整参数 JSON 与工具输出；
// - 工具结果只记录状态（完成/失败）；
// - 轮次摘要按界面同样限制前 8 行，并复用界面中文文案与耗时/成本格式。

import Foundation

public enum SessionLogMarkdown {
    /// 把一条消息渲染为追加到会话分片文件的 Markdown（以空行结尾）。
    /// 默认不展示的消息（思考过程）返回 nil，由调用方跳过。
    public static func entry(for message: ChatMessage) -> String? {
        let stamp = timestamp(message.timestamp)
        switch message.kind {
        case .user(let text):
            return section("用户消息 · \(stamp)", body: text)
        case .assistant(let text):
            return section("助手消息 · \(stamp)", body: text)
        case .thinking:
            return nil
        case .toolUse(_, let name, let inputJSON):
            let fields = toolInputFields(inputJSON)
            var lines: [String] = []
            if let machine = fields.machine { lines.append("机器：\(machine)") }
            if let summary = fields.summary { lines.append(summary) }
            return section("工具调用 · \(ToolDisplayName.zh(name)) · \(stamp)",
                           body: lines.joined(separator: "\n"))
        case .toolResult(_, let name, _, let isError, _):
            let status = isError ? "失败" : "完成"
            return "## 工具结果 · \(ToolDisplayName.zh(name)) · \(stamp)（\(status)）\n\n"
        case .system(let text):
            return section("系统消息 · \(stamp)", body: text)
        case .result(let summary, let costUSD, let durationMs, let isError):
            var lines = [isError ? "本轮出错" : "本轮完成"]
            let displaySummary = limitedLines(ResultSummaryDisplay.zh(summary), maxLines: 8)
            if !displaySummary.isEmpty { lines.append(displaySummary) }
            var details: [String] = []
            if let durationMs {
                details.append(String(format: "耗时：%.1f 秒", Double(durationMs) / 1000))
            }
            if let costUSD {
                details.append(String(format: "成本：$%.4f", costUSD))
            }
            if !details.isEmpty { lines.append(details.joined(separator: "；")) }
            return section("轮次结束 · \(stamp)", body: lines.joined(separator: "\n\n"))
        }
    }

    /// 本地时间 `yyyy-MM-dd HH:mm:ss`；每次创建格式化器，避免跨线程共享可变对象。
    public static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    // MARK: - 私有实现

    private static func section(_ title: String, body: String) -> String {
        body.isEmpty
            ? "## \(title)\n\n"
            : "## \(title)\n\n\(body)\n\n"
    }

    /// 与工具卡片默认摘要一致：machine 字段单独展示为机器标签，
    /// 摘要按 command/path/paths/pattern/dial_addr 优先，回退首个可读字段。
    private static func toolInputFields(_ json: String) -> (machine: String?, summary: String?) {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(
                with: data, options: [.fragmentsAllowed]) as? [String: Any] else {
            return (nil, nil)
        }
        let machine = (object["machine"] as? String).flatMap { value -> String? in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : value
        }
        let preferredKeys = ["command", "path", "paths", "pattern", "dial_addr"]
        var summary: String?
        for key in preferredKeys {
            if let value = object[key] as? String, !value.isEmpty {
                summary = value
                break
            }
            if let values = object[key] as? [Any], !values.isEmpty {
                let joined = values.compactMap { $0 as? String }.joined(separator: ", ")
                if !joined.isEmpty {
                    summary = joined
                    break
                }
            }
        }
        if summary == nil {
            for key in object.keys.sorted() {
                if let value = object[key] as? String, !value.isEmpty {
                    summary = "\(key): \(value)"
                    break
                }
            }
        }
        return (machine, summary)
    }

    /// 与界面 result 摘要的 lineLimit(8) 保持一致：最多保留前 8 行。
    private static func limitedLines(_ text: String, maxLines: Int) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > maxLines else { return text }
        return lines.prefix(maxLines).joined(separator: "\n") + "\n…"
    }
}
