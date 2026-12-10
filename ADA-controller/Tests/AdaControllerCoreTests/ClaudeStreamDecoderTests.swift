// ClaudeStreamDecoderTests.swift
// ClaudeStreamDecoder 的契约测试。
//
// 覆盖范围（与 Task 9 的解析规则一一对应）：
// - system：init / 其它 subtype / permission_denied（含刻意缺失可选字段）；
// - assistant：text、thinking、tool_use（input 为紧凑排序 JSON），未知块忽略；
// - user：tool_result 的字符串与块数组两种 content、is_error 默认 false；
// - stream_event：text_delta / thinking_delta，其它事件不产出；
// - tool_progress：elapsed_time_seconds 四舍五入为整数；
// - result：summary 回退链（result → subtype → 完成）与可选字段缺省；
// - control_request：can_use_tool 映射为权限请求（requestedAt 固定为 now），
//   其它 subtype 映射为控制请求（携带整个 request 的紧凑排序 JSON）；
// - control_response：request_id 与整个 response 的紧凑排序 JSON；
// - 未知 type → .unknown（不崩溃）；非法 JSON → .invalid（前缀截断 200 字符）；
// - 单行超过 1 MB 的文本块：不崩溃且文本长度保持。
//
// 所有断言使用固定输入与精确期望值（含 JSON 键排序结果），确保后续任务
// （ChatEventReducer、ControlChannel）依赖的字段契约稳定。

import Foundation
import XCTest
@testable import AdaControllerCore

final class ClaudeStreamDecoderTests: XCTestCase {

    private let decoder = ClaudeStreamDecoder()
    /// 固定时间：用于断言 PermissionRequest.requestedAt。
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - 测试支撑

    /// 把原始 JSON 文本包装为一行 Data（decode 的输入约定为单行，不含换行）。
    private func rawLine(_ json: String) -> Data {
        Data(json.utf8)
    }

    /// 用字典生成一行紧凑 JSON；构造失败时返回空 Data 让断言失败而不是崩溃。
    private func jsonLine(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    /// 断言一行恰好解码为一个 item，并返回它。
    private func single(_ line: Data,
                        file: StaticString = #filePath,
                        line fileLine: UInt = #line) -> ClaudeStreamItem? {
        let items = decoder.decode(line, now: now)
        XCTAssertEqual(items.count, 1, "期望恰好 1 个 item，实际 \(items)",
                       file: file, line: fileLine)
        return items.first
    }

    // MARK: - system 事件

    /// system/init → .event(.system(subtype: "init", sessionID:))；
    /// 同一行的 tools 等其它字段不产出额外 item。
    func testSystemInit() {
        let data = rawLine(#"{"type":"system","subtype":"init","session_id":"session-1","tools":["Bash"],"model":"opus"}"#)
        XCTAssertEqual(decoder.decode(data, now: now),
                       [.event(.system(subtype: "init", sessionID: "session-1"))])
    }

    /// 非 init / permission_denied 的 system subtype 原样透传（含 sessionID）。
    func testSystemOtherSubtype() {
        let data = rawLine(#"{"type":"system","subtype":"compact_boundary","session_id":"session-2"}"#)
        XCTAssertEqual(decoder.decode(data, now: now),
                       [.event(.system(subtype: "compact_boundary", sessionID: "session-2"))])
        // 缺少 session_id 时透传 nil。
        XCTAssertEqual(decoder.decode(jsonLine(["type": "system", "subtype": "api_retry"]), now: now),
                       [.event(.system(subtype: "api_retry", sessionID: nil))])
    }

    /// system/permission_denied → .permissionDenied(toolName, toolUseID)。
    func testSystemPermissionDenied() {
        let data = rawLine(#"{"type":"system","subtype":"permission_denied","tool_name":"Bash","tool_use_id":"toolu_1","session_id":"s"}"#)
        XCTAssertEqual(decoder.decode(data, now: now),
                       [.event(.permissionDenied(toolName: "Bash", toolUseID: "toolu_1"))])
    }

    /// permission_denied 缺少 tool_name / tool_use_id 时字段为 nil，不崩溃。
    func testSystemPermissionDeniedWithoutOptionalFields() {
        let data = rawLine(#"{"type":"system","subtype":"permission_denied"}"#)
        XCTAssertEqual(decoder.decode(data, now: now),
                       [.event(.permissionDenied(toolName: nil, toolUseID: nil))])
    }

    /// system/api_error 把 CLI 的可读原因带到界面，避免网关不可达时毫无反馈。
    func testSystemAPIErrorSurfacesDetail() {
        let formatted = "Connection refused — a firewall or proxy may be blocking it (ECONNREFUSED)"
        let withFormatted = rawLine(
            #"{"type":"system","subtype":"api_error","error":{"message":"Connection error.","formatted":"\#(formatted)"}}"#)
        XCTAssertEqual(decoder.decode(withFormatted, now: now),
                       [.event(.apiError(message: formatted))])

        // 没有 formatted 时回退 message；两者都缺失时使用固定文案。
        let messageOnly = rawLine(
            #"{"type":"system","subtype":"api_error","error":{"message":"Connection error."}}"#)
        XCTAssertEqual(decoder.decode(messageOnly, now: now),
                       [.event(.apiError(message: "Connection error."))])
        let noDetail = rawLine(#"{"type":"system","subtype":"api_error"}"#)
        XCTAssertEqual(decoder.decode(noDetail, now: now),
                       [.event(.apiError(message: "模型 API 连接失败"))])
    }

    // MARK: - assistant 内容块

    /// assistant 的 content 数组按顺序产出 text / thinking / tool_use；
    /// tool_use.input 为紧凑排序 JSON；未知块类型（redacted_thinking）忽略。
    func testAssistantContentBlocksInOrder() {
        let data = rawLine(#"""
        {"type":"assistant","message":{"role":"assistant","content":[
          {"type":"text","text":"你好"},
          {"type":"thinking","thinking":"思考中"},
          {"type":"tool_use","id":"toolu_1","name":"Bash","input":{"z":1,"a":{"y":2,"b":3}}},
          {"type":"redacted_thinking","data":"xxx"}
        ]},"session_id":"s"}
        """#)
        XCTAssertEqual(decoder.decode(data, now: now), [
            .event(.assistantText("你好")),
            .event(.assistantThinking("思考中")),
            .event(.toolUse(id: "toolu_1", name: "Bash",
                            inputJSON: #"{"a":{"b":3,"y":2},"z":1}"#)),
        ])
    }

    /// tool_use 缺少 input 时 inputJSON 回退为 "{}"，仍然产出事件。
    func testAssistantToolUseWithoutInputUsesEmptyObject() {
        let data = rawLine(#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_2","name":"mcp__ada__exec"}]}}"#)
        XCTAssertEqual(decoder.decode(data, now: now),
                       [.event(.toolUse(id: "toolu_2", name: "mcp__ada__exec", inputJSON: "{}"))])
    }

    // MARK: - user 内容块（tool_result）

    /// tool_result 的 content 为字符串时原样输出；is_error 缺省为 false；
    /// 非 tool_result 块（如用户文本）不产出 item。
    func testUserToolResultWithStringContent() {
        let data = rawLine(#"""
        {"type":"user","message":{"role":"user","content":[
          {"type":"text","text":"用户的输入"},
          {"type":"tool_result","tool_use_id":"toolu_1","content":"命令输出"}
        ]}}
        """#)
        XCTAssertEqual(decoder.decode(data, now: now),
                       [.event(.toolResult(id: "toolu_1", output: "命令输出", isError: false))])
    }

    /// tool_result 的 content 为块数组时依次拼接 text；非 text 块替换为
    /// "[non-text]"；is_error 透传 true。
    func testUserToolResultWithBlockArray() {
        let data = rawLine(#"""
        {"type":"user","message":{"role":"user","content":[
          {"type":"tool_result","tool_use_id":"toolu_2","is_error":true,"content":[
            {"type":"text","text":"第一段"},
            {"type":"image","source":{"type":"base64","data":"..."}},
            {"type":"text","text":"第二段"}
          ]}
        ]}}
        """#)
        XCTAssertEqual(decoder.decode(data, now: now),
                       [.event(.toolResult(id: "toolu_2",
                                           output: "第一段[non-text]第二段",
                                           isError: true))])
    }

    // MARK: - stream_event 增量

    /// content_block_delta + text_delta → .textDelta。
    func testStreamEventTextDelta() {
        let data = rawLine(#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"增量"}},"session_id":"s"}"#)
        XCTAssertEqual(decoder.decode(data, now: now), [.event(.textDelta("增量"))])
    }

    /// content_block_delta + thinking_delta → .thinkingDelta。
    func testStreamEventThinkingDelta() {
        let data = rawLine(#"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"想"}}}"#)
        XCTAssertEqual(decoder.decode(data, now: now), [.event(.thinkingDelta("想"))])
    }

    /// 其它 stream_event（content_block_start、input_json_delta 等）不产出 item。
    func testStreamEventOtherPayloadsProduceNoItems() {
        let start = rawLine(#"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}}"#)
        XCTAssertEqual(decoder.decode(start, now: now), [])

        let inputDelta = rawLine(#"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"input_json_delta","partial_json":"{\"a\":"}}}"#)
        XCTAssertEqual(decoder.decode(inputDelta, now: now), [])
    }

    // MARK: - tool_progress

    /// tool_progress 的 elapsed_time_seconds（数值）四舍五入为 Int。
    func testToolProgressRoundsElapsedSeconds() {
        let data = rawLine(#"{"type":"tool_progress","tool_use_id":"toolu_1","tool_name":"mcp__ada__exec","elapsed_time_seconds":1.6}"#)
        XCTAssertEqual(decoder.decode(data, now: now),
                       [.event(.toolProgress(id: "toolu_1", name: "mcp__ada__exec",
                                             elapsedSeconds: 2))])

        let down = rawLine(#"{"type":"tool_progress","tool_use_id":"toolu_1","tool_name":"mcp__ada__exec","elapsed_time_seconds":4.4}"#)
        XCTAssertEqual(decoder.decode(down, now: now),
                       [.event(.toolProgress(id: "toolu_1", name: "mcp__ada__exec",
                                             elapsedSeconds: 4))])

        // 异常大数值不得触发 Int 转换崩溃（trap），回退为 0。
        let huge = rawLine(#"{"type":"tool_progress","tool_use_id":"toolu_1","tool_name":"mcp__ada__exec","elapsed_time_seconds":1e300}"#)
        XCTAssertEqual(decoder.decode(huge, now: now),
                       [.event(.toolProgress(id: "toolu_1", name: "mcp__ada__exec",
                                             elapsedSeconds: 0))])
    }

    // MARK: - result

    /// result 成功事件：summary 取 result 文本，cost/duration/session 透传。
    func testResultSuccess() {
        let data = rawLine(#"{"type":"result","subtype":"success","is_error":false,"result":"完成远程命令","total_cost_usd":0.0123,"duration_ms":1234,"session_id":"sess-9"}"#)
        XCTAssertEqual(decoder.decode(data, now: now), [
            .event(.result(isError: false,
                           summary: "完成远程命令",
                           costUSD: 0.0123,
                           durationMs: 1234,
                           sessionID: "sess-9")),
        ])
    }

    /// result 的 summary 回退链：空 result → subtype；二者皆无 → "完成"；
    /// is_error 缺省 false；可选字段缺省为 nil。
    func testResultSummaryFallbackChain() {
        let subtypeOnly = rawLine(#"{"type":"result","subtype":"error_max_turns","result":"","is_error":true}"#)
        XCTAssertEqual(decoder.decode(subtypeOnly, now: now), [
            .event(.result(isError: true,
                           summary: "error_max_turns",
                           costUSD: nil,
                           durationMs: nil,
                           sessionID: nil)),
        ])

        let bare = rawLine(#"{"type":"result","is_error":false}"#)
        XCTAssertEqual(decoder.decode(bare, now: now), [
            .event(.result(isError: false,
                           summary: "完成",
                           costUSD: nil,
                           durationMs: nil,
                           sessionID: nil)),
        ])
    }

    // MARK: - control_request（权限）

    /// control_request + can_use_tool → .permissionRequest：
    /// id 与 requestID 一致，requestedAt 为注入的 now，input 为紧凑排序 JSON。
    func testControlRequestCanUseTool() {
        let data = rawLine(#"""
        {"type":"control_request","request_id":"req_1","request":{
          "subtype":"can_use_tool","tool_name":"Bash",
          "input":{"timeout":3,"command":"ls -la"},
          "tool_use_id":"toolu_01","permission_suggestions":[],
          "blocked_path":null,"decision_reason":"rule"}}
        """#)
        XCTAssertEqual(decoder.decode(data, now: now), [
            .permissionRequest(requestID: "req_1",
                               request: PermissionRequest(id: "req_1",
                                                          toolName: "Bash",
                                                          inputJSON: #"{"command":"ls -la","timeout":3}"#,
                                                          toolUseID: "toolu_01",
                                                          requestedAt: now)),
        ])
    }

    /// can_use_tool 缺少 tool_name / input / tool_use_id 时：
    /// toolName 回退 "unknown"、inputJSON 回退 "{}"、toolUseID 为 nil。
    func testControlRequestCanUseToolDefaults() {
        let data = rawLine(#"{"type":"control_request","request_id":"req_2","request":{"subtype":"can_use_tool"}}"#)
        XCTAssertEqual(decoder.decode(data, now: now), [
            .permissionRequest(requestID: "req_2",
                               request: PermissionRequest(id: "req_2",
                                                          toolName: "unknown",
                                                          inputJSON: "{}",
                                                          toolUseID: nil,
                                                          requestedAt: now)),
        ])
    }

    // MARK: - control_request（其它 subtype）

    /// 非 can_use_tool 的 control_request → .controlRequest，
    /// requestJSON 为整个 request 对象的紧凑排序 JSON。
    func testControlRequestOtherSubtype() {
        let data = rawLine(#"{"type":"control_request","request_id":"req_3","request":{"subtype":"set_model","model":"opus"}}"#)
        XCTAssertEqual(decoder.decode(data, now: now), [
            .controlRequest(ControlRequest(requestID: "req_3",
                                           subtype: "set_model",
                                           requestJSON: #"{"model":"opus","subtype":"set_model"}"#)),
        ])
    }

    // MARK: - control_response

    /// control_response → .controlResponse：requestID 取 response.request_id，
    /// responseJSON 为整个 response 对象的紧凑排序 JSON。
    func testControlResponse() {
        let data = rawLine(#"{"type":"control_response","response":{"subtype":"success","request_id":"req_1","response":{"behavior":"allow"}}}"#)
        XCTAssertEqual(decoder.decode(data, now: now), [
            .controlResponse(requestID: "req_1",
                             responseJSON: #"{"request_id":"req_1","response":{"behavior":"allow"},"subtype":"success"}"#),
        ])
    }

    // MARK: - control_cancel_request（撤回）

    /// 顶层 control_cancel_request：按 request_id 撤回未回执的请求；
    /// 缺少 request_id 时无法定位目标，整行忽略（不崩溃）。
    func testControlCancelRequestTopLevel() {
        let data = rawLine(#"{"type":"control_cancel_request","request_id":"req_7"}"#)
        XCTAssertEqual(decoder.decode(data, now: now), [.controlCancelRequest(requestID: "req_7")])

        let missing = rawLine(#"{"type":"control_cancel_request","request":{}}"#)
        XCTAssertEqual(decoder.decode(missing, now: now), [])
    }

    /// 包装在 control_request 内的撤回请求（request.subtype == "control_cancel_request"）：
    /// 目标 id 优先取内层 request.request_id，缺失时回退到信封 request_id。
    func testControlCancelRequestWrappedInControlRequest() {
        let nested = rawLine(#"{"type":"control_request","request_id":"cancel_1","request":{"subtype":"control_cancel_request","request_id":"req_8"}}"#)
        XCTAssertEqual(decoder.decode(nested, now: now), [.controlCancelRequest(requestID: "req_8")])

        let fallback = rawLine(#"{"type":"control_request","request_id":"req_9","request":{"subtype":"control_cancel_request"}}"#)
        XCTAssertEqual(decoder.decode(fallback, now: now), [.controlCancelRequest(requestID: "req_9")])
    }

    // MARK: - 未知与非法输入

    /// 未知顶层 type → .unknown(type)（原样保留 type），不崩溃。
    func testUnknownTypeIsReported() {
        let data = rawLine(#"{"type":"future_event","payload":{"x":1}}"#)
        XCTAssertEqual(decoder.decode(data, now: now), [.unknown(type: "future_event")])
    }

    /// 合法 JSON 对象但缺少 type 字段：按未知类型处理（type 为空字符串），不崩溃。
    func testMissingTypeIsTreatedAsUnknown() {
        let data = rawLine(#"{"payload":{"x":1}}"#)
        XCTAssertEqual(decoder.decode(data, now: now), [.unknown(type: "")])
    }

    /// 非法 JSON → .invalid(前缀)；前缀为原文前 200 个字符。
    func testMalformedJSONBecomesInvalid() {
        let truncated = rawLine(#"{"type":"assistant","#)
        let items = decoder.decode(truncated, now: now)
        XCTAssertEqual(items.count, 1)
        guard case .invalid(let prefix)? = items.first else {
            return XCTFail("非法 JSON 应产出 .invalid，实际 \(items)")
        }
        XCTAssertEqual(prefix, #"{"type":"assistant","#)

        // 超长非法行：前缀截断到 200 字符。
        let garbage = String(repeating: "x", count: 500)
        let longItems = decoder.decode(rawLine(garbage), now: now)
        XCTAssertEqual(longItems.count, 1)
        guard case .invalid(let longPrefix)? = longItems.first else {
            return XCTFail("非法 JSON 应产出 .invalid，实际 \(longItems)")
        }
        XCTAssertEqual(longPrefix.count, 200)
        XCTAssertEqual(longPrefix, String(garbage.prefix(200)))
    }

    /// 空 Data（读空行）同样归入 .invalid，不崩溃。
    func testEmptyLineBecomesInvalid() {
        let items = decoder.decode(Data(), now: now)
        XCTAssertEqual(items, [.invalid("")])
    }

    /// 超过 1 MB 的单行文本块：解码不崩溃，文本长度完整保持。
    func testLargeTextBlockPreservesContent() {
        let text = String(repeating: "a", count: 1_100_000)
        let data = jsonLine([
            "type": "assistant",
            "message": [
                "role": "assistant",
                "content": [["type": "text", "text": text]],
            ],
        ])
        XCTAssertGreaterThan(data.count, 1_000_000, "fixture 应确实超过 1 MB")

        let items = decoder.decode(data, now: now)
        XCTAssertEqual(items.count, 1)
        guard case .event(.assistantText(let decoded))? = items.first else {
            return XCTFail("大文本块应解码为 assistantText，实际 \(items)")
        }
        XCTAssertEqual(decoded.count, text.count, "文本长度应完整保持")
        XCTAssertEqual(decoded, text)
    }
}
