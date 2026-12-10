// ClaudeStreamDecoder.swift
// 把 claude CLI 在 stdout 上输出的单行 stream-json（NDJSON）解码为 ClaudeStreamItem。
//
// 依据 CLI 2.1.296 / Agent SDK 0.3.x 的宿主协议（设计文档 §6.5）：
// - 一行 JSON 的顶层 type 决定后续分支；assistant/user 的 content 数组可产出多个 item；
// - 未知顶层 type 返回 .unknown(type)，非法 JSON 返回 .invalid(前缀)，两者都不抛错；
// - 所有字段读取均为可选（as?）并带缺省值，绝不强转；对缺失字段的容错策略：
//   * assistant 的 text/thinking 块缺内容 → 跳过该块；
//   * tool_use 缺 id/name → 跳过；缺 input → "{}"；
//   * user 的 tool_result 缺 tool_use_id → 跳过；缺 content → ""；is_error 缺省 false；
//   * tool_progress 缺 id/name → 跳过；elapsed_time_seconds 缺省 0；
//   * result 的 summary 依次回退 result 文本 → subtype → "完成"；
//   * control_request 缺 request_id → 跳过；can_use_tool 缺 tool_name → "unknown"、
//     缺 input → "{}"、缺 tool_use_id → nil；control_response 缺 request_id → 跳过；
//   * control_cancel_request 缺 request_id → 跳过（无法定位被撤回的请求）；
//     request.subtype == "control_cancel_request" 时目标 id 优先取内层
//     request.request_id，缺失回退信封 request_id；
// - JSON 字符串统一「紧凑 + 键排序」输出，保证相同语义稳定可比；
// - decode 接收 now 参数，PermissionRequest.requestedAt 与其它时间字段使用注入值，
//   测试可固定时间。
//
// 该类型是无状态的纯函数包装（struct + 无存储属性），可在任意线程/actor 复用。

import Foundation

/// claude stream-json 单行解码器。
///
/// 使用方式：调用方按行切分 stdout（去掉换行），把每行的 Data 交给 `decode(_:now:)`，
/// 并按返回数组顺序消费；同一行可能包含多个 item。
public struct ClaudeStreamDecoder {

    /// 创建解码器；无状态，可安全复用。
    public init() {}

    /// 解码一行 stdout。
    ///
    /// - Parameters:
    ///   - line: 单行 NDJSON 的原始字节（不含行尾换行也可）。
    ///   - now: 注入的当前时间，用于 PermissionRequest.requestedAt。
    /// - Returns: 该行的全部解析结果；模型保证不抛错：
    ///   非法 JSON → `[.invalid(前 200 字符)]`；未知/缺失 type → `[.unknown]`；
    ///   合法但无可消费内容 → `[]`。
    public func decode(_ line: Data, now: Date = Date()) -> [ClaudeStreamItem] {
        // 1. 解析 JSON：失败或顶层不是对象时，按非法行处理并保留前缀供排查。
        guard let object = try? JSONSerialization.jsonObject(with: line),
              let dictionary = object as? [String: Any] else {
            return [.invalid(Self.prefix(of: line))]
        }
        // 2. 顶层 type 缺失（或非字符串）无法分发；按未知类型建模而不是丢弃。
        guard let type = dictionary["type"] as? String else {
            return [.unknown(type: "")]
        }
        // 3. 按顶层 type 分发；未知类型原样报告，保证向前兼容新版本 CLI。
        switch type {
        case "system":
            return decodeSystem(dictionary)
        case "assistant":
            return decodeAssistant(dictionary)
        case "user":
            return decodeUser(dictionary)
        case "stream_event":
            return decodeStreamEvent(dictionary)
        case "tool_progress":
            return decodeToolProgress(dictionary)
        case "result":
            return decodeResult(dictionary)
        case "control_request":
            return decodeControlRequest(dictionary, now: now)
        case "control_response":
            return decodeControlResponse(dictionary)
        case "control_cancel_request":
            return decodeControlCancelRequest(dictionary)
        default:
            return [.unknown(type: type)]
        }
    }

    // MARK: - 各顶层类型的分支解析

    /// system：init 与其它 subtype → .system；permission_denied → .permissionDenied。
    private func decodeSystem(_ dictionary: [String: Any]) -> [ClaudeStreamItem] {
        let subtype = dictionary["subtype"] as? String ?? ""
        // 权限被拒是独立事件；tool_name / tool_use_id 允许缺失（CLI 版本差异）。
        if subtype == "permission_denied" {
            return [.event(.permissionDenied(toolName: dictionary["tool_name"] as? String,
                                             toolUseID: dictionary["tool_use_id"] as? String))]
        }
        // 模型 API 失败：CLI 可能在网络/网关不可达时反复重试；把原因出示给用户，
        // 否则界面会长时间毫无反馈。
        if subtype == "api_error" {
            let error = dictionary["error"] as? [String: Any]
            let detail = (error?["formatted"] as? String)
                ?? (error?["message"] as? String)
                ?? "模型 API 连接失败"
            return [.event(.apiError(message: detail))]
        }
        return [.event(.system(subtype: subtype,
                               sessionID: dictionary["session_id"] as? String))]
    }

    /// assistant：遍历 message.content，按块类型产出 text / thinking / tool_use；
    /// 其它块类型（redacted_thinking、image 等）一律忽略。
    private func decodeAssistant(_ dictionary: [String: Any]) -> [ClaudeStreamItem] {
        guard let message = dictionary["message"] as? [String: Any],
              let blocks = message["content"] as? [[String: Any]] else {
            return []
        }
        var items: [ClaudeStreamItem] = []
        for block in blocks {
            switch block["type"] as? String {
            case "text":
                if let text = block["text"] as? String {
                    items.append(.event(.assistantText(text)))
                }
            case "thinking":
                if let thinking = block["thinking"] as? String {
                    items.append(.event(.assistantThinking(thinking)))
                }
            case "tool_use":
                // id/name 是后续 tool_result 关联与卡片展示的必需字段；缺失则跳过。
                if let id = block["id"] as? String, let name = block["name"] as? String {
                    items.append(.event(.toolUse(id: id,
                                                 name: name,
                                                 inputJSON: compactJSON(block["input"]))))
                }
            default:
                break
            }
        }
        return items
    }

    /// user：只消费 content 数组中的 tool_result 块，产出 .toolResult。
    /// 用户轮次输入的 text 块等其它类型不产出事件。
    private func decodeUser(_ dictionary: [String: Any]) -> [ClaudeStreamItem] {
        guard let message = dictionary["message"] as? [String: Any],
              let blocks = message["content"] as? [[String: Any]] else {
            return []
        }
        var items: [ClaudeStreamItem] = []
        for block in blocks where block["type"] as? String == "tool_result" {
            guard let toolUseID = block["tool_use_id"] as? String else { continue }
            let isError = (block["is_error"] as? Bool) ?? false
            items.append(.event(.toolResult(id: toolUseID,
                                            output: toolResultOutput(block["content"]),
                                            isError: isError)))
        }
        return items
    }

    /// tool_result.content 的两种形态：
    /// - 字符串：原样返回；
    /// - 块数组：依次拼接 text，非 text 块（image 等）替换为 "[non-text]"；
    /// - 缺失或其它类型：返回空字符串。
    private func toolResultOutput(_ content: Any?) -> String {
        if let text = content as? String {
            return text
        }
        guard let blocks = content as? [[String: Any]] else {
            return ""
        }
        var output = ""
        for block in blocks {
            if block["type"] as? String == "text", let text = block["text"] as? String {
                output += text
            } else {
                output += "[non-text]"
            }
        }
        return output
    }

    /// stream_event：只处理 content_block_delta 的 text_delta / thinking_delta；
    /// message_start、content_block_start、input_json_delta 等不产出事件。
    private func decodeStreamEvent(_ dictionary: [String: Any]) -> [ClaudeStreamItem] {
        guard let event = dictionary["event"] as? [String: Any],
              event["type"] as? String == "content_block_delta",
              let delta = event["delta"] as? [String: Any] else {
            return []
        }
        switch delta["type"] as? String {
        case "text_delta":
            if let text = delta["text"] as? String {
                return [.event(.textDelta(text))]
            }
        case "thinking_delta":
            if let thinking = delta["thinking"] as? String {
                return [.event(.thinkingDelta(thinking))]
            }
        default:
            break
        }
        return []
    }

    /// tool_progress：工具运行心跳。elapsed_time_seconds 可能是整数或小数，
    /// 统一四舍五入为 Int；缺失时按 0 处理。
    private func decodeToolProgress(_ dictionary: [String: Any]) -> [ClaudeStreamItem] {
        guard let id = dictionary["tool_use_id"] as? String,
              let name = dictionary["tool_name"] as? String else {
            return []
        }
        let seconds = (dictionary["elapsed_time_seconds"] as? NSNumber)?.doubleValue ?? 0
        // Int(exactly:) 对超范围/非有限值返回 nil，避免恶意或异常数值导致 trap；
        // rounded() 已保证整数，正常数值可精确转换。
        let elapsed = Int(exactly: seconds.rounded()) ?? 0
        return [.event(.toolProgress(id: id,
                                     name: name,
                                     elapsedSeconds: elapsed))]
    }

    /// result：一轮生成结束。summary 回退链为 result 文本 → subtype → "完成"，
    /// 保证 UI 永远有可展示的收尾文案。
    private func decodeResult(_ dictionary: [String: Any]) -> [ClaudeStreamItem] {
        let isError = (dictionary["is_error"] as? Bool) ?? false
        let resultText = dictionary["result"] as? String ?? ""
        let subtype = dictionary["subtype"] as? String ?? ""
        let summary: String
        if !resultText.isEmpty {
            summary = resultText
        } else if !subtype.isEmpty {
            summary = subtype
        } else {
            summary = "完成"
        }
        return [.event(.result(isError: isError,
                               summary: summary,
                               costUSD: dictionary["total_cost_usd"] as? Double,
                               durationMs: dictionary["duration_ms"] as? Int,
                               sessionID: dictionary["session_id"] as? String))]
    }

    /// control_request：can_use_tool 映射为权限询问，撤回映射为 .controlCancelRequest，
    /// 其余 subtype 映射为普通控制请求。
    /// 缺少 request_id 时无法回执，直接丢弃（fail closed 由控制通道保证）。
    private func decodeControlRequest(_ dictionary: [String: Any], now: Date) -> [ClaudeStreamItem] {
        guard let requestID = dictionary["request_id"] as? String else {
            return []
        }
        let request = dictionary["request"] as? [String: Any]
        let subtype = request?["subtype"] as? String ?? ""

        // 撤回请求可能被包装在 control_request 里：目标 id 优先取内层
        // request.request_id；内层缺失时回退到信封 request_id（撤回未知 id
        // 在控制通道是安全空操作，保持 fail closed）。
        if subtype == "control_cancel_request" {
            let target = request?["request_id"] as? String ?? requestID
            return [.controlCancelRequest(requestID: target)]
        }

        if let request, subtype == "can_use_tool" {
            // can_use_tool 的字段都有文档化缺省值，保证权限 sheet 始终可呈现。
            let input: Any = request["input"] ?? [String: Any]()
            let permission = PermissionRequest(id: requestID,
                                               toolName: request["tool_name"] as? String ?? "unknown",
                                               inputJSON: compactJSON(input),
                                               toolUseID: request["tool_use_id"] as? String,
                                               requestedAt: now)
            return [.permissionRequest(requestID: requestID, request: permission)]
        }

        // 其它 subtype（initialize/interrupt/set_model/set_permission_mode 等）：
        // 整个 request 对象原样交给 ControlChannel 处理。
        return [.controlRequest(ControlRequest(requestID: requestID,
                                               subtype: subtype,
                                               requestJSON: compactJSON(dictionary["request"])))]
    }

    /// control_response：CLI 对 App 主动请求的回执；缺少 response.request_id 时丢弃。
    private func decodeControlResponse(_ dictionary: [String: Any]) -> [ClaudeStreamItem] {
        guard let response = dictionary["response"] as? [String: Any],
              let requestID = response["request_id"] as? String else {
            return []
        }
        return [.controlResponse(requestID: requestID,
                                 responseJSON: compactJSON(response))]
    }

    /// control_cancel_request：CLI 撤回一个未回执的控制请求（设计文档 §6.5）。
    /// request_id 是被撤回请求的 id；缺失时无法定位目标，整行忽略。
    private func decodeControlCancelRequest(_ dictionary: [String: Any]) -> [ClaudeStreamItem] {
        guard let requestID = dictionary["request_id"] as? String else {
            return []
        }
        return [.controlCancelRequest(requestID: requestID)]
    }

    // MARK: - 私有工具

    /// 把任意已解析的 JSON 值序列化为「紧凑 + 键排序」字符串。
    ///
    /// - .sortedKeys：相同语义产出稳定文本，方便测试断言与 UI 去重；
    /// - .withoutEscapingSlashes：保留路径中的 `/`，避免显示成 `\/tmp`；
    /// - .fragmentsAllowed：允许字符串/数字等 JSON 片段作为顶层值，
    ///   防御未来事件把 input 等字段写成非对象。
    ///
    /// 输入均来自 JSONSerialization 的解析结果，正常不会失败；一旦失败回退 `{}`，
    /// 确保解码路径没有任何可崩溃分支。
    private func compactJSON(_ value: Any?) -> String {
        guard let value else { return "{}" }
        let options: JSONSerialization.WritingOptions = [
            .sortedKeys,
            .withoutEscapingSlashes,
            .fragmentsAllowed,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: options),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    /// 非法行的人类可读前缀：优先按 UTF-8 解码，失败时用替换字符兜底，
    /// 截取前 200 个字符，避免把超长坏行原样塞进 UI/日志。
    private static func prefix(of line: Data) -> String {
        let text = String(data: line, encoding: .utf8)
            ?? String(decoding: line, as: UTF8.self)
        return String(text.prefix(200))
    }
}
