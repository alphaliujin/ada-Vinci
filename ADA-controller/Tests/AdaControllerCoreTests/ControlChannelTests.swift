// ControlChannelTests.swift
// ControlChannel 的契约测试（设计文档 §6.5 / §6.7 的 stdio 控制协议）。
//
// 覆盖：
// - can_use_tool → 权限决定 → 精确的 control_response JSON（allow / deny 两种行为）；
// - 非 can_use_tool 的 CLI control_request → 错误回执而不是崩溃；
// - unknown / invalid / 业务事件 → 不回写任何内容（fail closed）；
// - control_cancel_request → 只撤回权限询问，不回写；
// - App 主动请求（interrupt / set_model / set_permission_mode）：
//   写出行形状精确、request_id 为 UUID、并发请求按各自 id 匹配回执；
// - 无回执时超时返回 false（fail closed，不重试）；
// - PermissionMode.cliValue 的映射与 set_permission_mode 一致。
//
// 所有等待回执的操作都套 withTimeout，超时实现有缺陷时测试失败而不是卡死。

import Foundation
import XCTest
@testable import AdaControllerCore

/// 一条已写出的 App 主动 control_request 的可断言快照（只保留 Sendable 值）。
private struct SentControlRequest: Sendable, Equatable {
    /// control_request 信封上的 request_id。
    let requestID: String
    /// request 对象的字符串字段（subtype/model/mode 等）。
    let request: [String: String]
}

/// 记录 ControlChannel 写出的完整 NDJSON 行（actor 保证并发安全）。
private actor RecordingWriter {
    private(set) var lines: [Data] = []

    /// 追加一行写出的数据。
    func append(_ data: Data) {
        lines.append(data)
    }

    /// 已写出的行数。
    func count() -> Int {
        lines.count
    }

    /// 每行按 UTF-8 解码后的原文（用于精确断言，含行尾换行）。
    func lineTexts() -> [String] {
        lines.map { String(decoding: $0, as: UTF8.self) }
    }

    /// 按 request.subtype 查找已写出的 App 主动 control_request；
    /// 找不到返回 nil（便于断言与失败信息定位）。
    func controlRequest(subtype: String) -> SentControlRequest? {
        for line in lines {
            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  object["type"] as? String == "control_request",
                  let requestID = object["request_id"] as? String,
                  let request = object["request"] as? [String: Any],
                  request["subtype"] as? String == subtype else {
                continue
            }
            var fields: [String: String] = [:]
            for (key, value) in request {
                fields[key] = value as? String
            }
            return SentControlRequest(requestID: requestID, request: fields)
        }
        return nil
    }
}

/// 可编程的权限询问桩：按顺序返回预设决定，并记录被询问 / 被撤回的请求 id。
private actor FakePrompter: PermissionPrompting {
    /// 尚未消费的预设决定；耗尽后回退为拒绝（fail closed）。
    private var decisions: [PermissionDecision]
    /// 被询问过的请求 id（按调用顺序）。
    private(set) var askedRequestIDs: [String] = []
    /// 被撤回的请求 id（按调用顺序）。
    private(set) var cancelledRequestIDs: [String] = []

    init(decisions: [PermissionDecision] = []) {
        self.decisions = decisions
    }

    func ask(_ request: PermissionRequest) async -> PermissionDecision {
        askedRequestIDs.append(request.id)
        guard !decisions.isEmpty else {
            return PermissionDecision(choice: .deny, message: "用户拒绝")
        }
        return decisions.removeFirst()
    }

    func cancel(_ requestID: String) async {
        cancelledRequestIDs.append(requestID)
    }
}

final class ControlChannelTests: XCTestCase {

    /// 固定时间：请求比较不依赖当前时钟。
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    /// 构造一个权限请求。
    private func makeRequest(id: String) -> PermissionRequest {
        PermissionRequest(id: id,
                          toolName: "Bash",
                          inputJSON: #"{"command":"ls"}"#,
                          toolUseID: "toolu_1",
                          requestedAt: now)
    }

    /// 构造被测通道：写出落到 RecordingWriter，权限询问交给 FakePrompter。
    private func makeChannel(writer: RecordingWriter,
                             requestTimeout: TimeInterval = 1,
                             prompter: FakePrompter) -> ControlChannel {
        ControlChannel(write: { data in await writer.append(data) },
                       requestTimeout: requestTimeout,
                       prompter: prompter)
    }

    // MARK: - CLI 权限询问（can_use_tool）

    /// 允许（一次 / 本会话）都回写 behavior=allow；写出为一行、精确 JSON。
    func testCanUseToolAllowWritesControlResponse() async throws {
        let writer = RecordingWriter()
        let prompter = FakePrompter(decisions: [
            PermissionDecision(choice: .allowOnce),
            PermissionDecision(choice: .allowSession),
        ])
        let channel = makeChannel(writer: writer, prompter: prompter)

        await channel.handle(.permissionRequest(requestID: "req_1", request: makeRequest(id: "req_1")))
        await channel.handle(.permissionRequest(requestID: "req_2", request: makeRequest(id: "req_2")))

        let texts = await writer.lineTexts()
        XCTAssertEqual(texts, [
            #"{"response":{"request_id":"req_1","response":{"behavior":"allow"},"subtype":"success"},"type":"control_response"}"# + "\n",
            #"{"response":{"request_id":"req_2","response":{"behavior":"allow"},"subtype":"success"},"type":"control_response"}"# + "\n",
        ])
        let asked = await prompter.askedRequestIDs
        XCTAssertEqual(asked, ["req_1", "req_2"], "每个权限请求都应经过 prompter")
    }

    /// 拒绝回写 behavior=deny：决定未带 message 时使用精确文案「用户拒绝」，
    /// 带 message 时原样透传。
    func testCanUseToolDenyWritesMessage() async throws {
        let writer = RecordingWriter()
        let prompter = FakePrompter(decisions: [
            PermissionDecision(choice: .deny),
            PermissionDecision(choice: .deny, message: "策略禁止"),
        ])
        let channel = makeChannel(writer: writer, prompter: prompter)

        await channel.handle(.permissionRequest(requestID: "req_1", request: makeRequest(id: "req_1")))
        await channel.handle(.permissionRequest(requestID: "req_2", request: makeRequest(id: "req_2")))

        let texts = await writer.lineTexts()
        XCTAssertEqual(texts, [
            #"{"response":{"request_id":"req_1","response":{"behavior":"deny","message":"用户拒绝"},"subtype":"success"},"type":"control_response"}"# + "\n",
            #"{"response":{"request_id":"req_2","response":{"behavior":"deny","message":"策略禁止"},"subtype":"success"},"type":"control_response"}"# + "\n",
        ])
    }

    /// 防御路径：若 can_use_tool 以 .controlRequest 形式到达（解码器通常已拆成
    /// .permissionRequest），控制通道仍应解析 requestJSON 并正常询问。
    func testCanUseToolControlRequestItemIsPrompted() async throws {
        let writer = RecordingWriter()
        let prompter = FakePrompter(decisions: [PermissionDecision(choice: .allowOnce)])
        let channel = makeChannel(writer: writer, prompter: prompter)

        let requestJSON = #"{"input":{"command":"ls"},"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"toolu_9"}"#
        await channel.handle(.controlRequest(ControlRequest(requestID: "req_6",
                                                            subtype: "can_use_tool",
                                                            requestJSON: requestJSON)))

        let asked = await prompter.askedRequestIDs
        XCTAssertEqual(asked, ["req_6"])
        let texts = await writer.lineTexts()
        XCTAssertEqual(texts, [
            #"{"response":{"request_id":"req_6","response":{"behavior":"allow"},"subtype":"success"},"type":"control_response"}"# + "\n",
        ])
    }

    // MARK: - CLI 其它控制请求与未知输入

    /// 非 can_use_tool 的 control_request（如 initialize）→ 错误回执，不崩溃。
    func testUnknownControlRequestGetsErrorResponseNotCrash() async throws {
        let writer = RecordingWriter()
        let prompter = FakePrompter()
        let channel = makeChannel(writer: writer, prompter: prompter)

        await channel.handle(.controlRequest(ControlRequest(requestID: "req_9",
                                                            subtype: "initialize",
                                                            requestJSON: #"{"subtype":"initialize"}"#)))

        let texts = await writer.lineTexts()
        XCTAssertEqual(texts, [
            #"{"response":{"error":"不支持的控制请求：initialize","request_id":"req_9","subtype":"error"},"type":"control_response"}"# + "\n",
        ])
    }

    /// unknown / invalid / 普通业务事件不产生任何写出（未知输入 fail closed）。
    func testUnknownAndInvalidItemsWriteNothing() async throws {
        let writer = RecordingWriter()
        let prompter = FakePrompter()
        let channel = makeChannel(writer: writer, prompter: prompter)

        await channel.handle(.unknown(type: "future_event"))
        await channel.handle(.invalid("{bad json"))
        await channel.handle(.event(.textDelta("增量")))

        let count = await writer.count()
        XCTAssertEqual(count, 0, "未知/非法输入不应产生控制输出")
    }

    /// CLI 撤回请求：通知 prompter.cancel，本身不回写任何内容。
    func testControlCancelRequestCancelsPrompterWithoutWriting() async throws {
        let writer = RecordingWriter()
        let prompter = FakePrompter()
        let channel = makeChannel(writer: writer, prompter: prompter)

        await channel.handle(.controlCancelRequest(requestID: "req_5"))

        let cancelled = await prompter.cancelledRequestIDs
        XCTAssertEqual(cancelled, ["req_5"])
        let count = await writer.count()
        XCTAssertEqual(count, 0, "撤回请求本身不应回写")
    }

    // MARK: - App 主动请求（interrupt / set_model / set_permission_mode）

    /// interrupt 写出精确形状的 control_request（request_id 为新 UUID），
    /// 收到同 id 的 success 回执后返回 true。
    func testInterruptSendsControlRequestAndResolvesOnResponse() async throws {
        let writer = RecordingWriter()
        let prompter = FakePrompter()
        let channel = makeChannel(writer: writer, requestTimeout: 1, prompter: prompter)

        let interruptTask = Task { await channel.interrupt() }
        let wrote = await waitUntil { await writer.count() == 1 }
        XCTAssertTrue(wrote, "interrupt 应先写出 control_request")

        guard let sent = await writer.controlRequest(subtype: "interrupt") else {
            return XCTFail("应写出 interrupt control_request")
        }
        XCTAssertNotNil(UUID(uuidString: sent.requestID), "request_id 应为 UUID")

        let texts = await writer.lineTexts()
        XCTAssertEqual(texts, [
            #"{"request":{"subtype":"interrupt"},"request_id":"\#(sent.requestID)","type":"control_request"}"# + "\n",
        ])

        // 通过 handle 路由 control_response：按 request_id 匹配后 interrupt 返回 true。
        let responseJSON = #"{"subtype":"success","request_id":"\#(sent.requestID)"}"#
        await channel.handle(.controlResponse(requestID: sent.requestID, responseJSON: responseJSON))

        let succeeded = try await withTimeout { await interruptTask.value }
        XCTAssertTrue(succeeded)
    }

    /// set_model / set_permission_mode 并发发出：各自 request_id 独立，
    /// 回执按 id 精确匹配（一个 success、一个 error → 两个等待方分别得到 true/false）。
    func testModelAndPermissionModeRequestsRoundTrip() async throws {
        let writer = RecordingWriter()
        let prompter = FakePrompter()
        let channel = makeChannel(writer: writer, requestTimeout: 1, prompter: prompter)

        let modelTask = Task { await channel.setModel("opus") }
        let modeTask = Task { await channel.setPermissionMode(.acceptEdits) }
        let wrote = await waitUntil { await writer.count() == 2 }
        XCTAssertTrue(wrote, "应写出两条 control_request")

        guard let model = await writer.controlRequest(subtype: "set_model"),
              let mode = await writer.controlRequest(subtype: "set_permission_mode") else {
            return XCTFail("应写出 set_model 与 set_permission_mode 两条请求")
        }
        XCTAssertNotEqual(model.requestID, mode.requestID, "并发请求必须使用不同 request_id")
        XCTAssertEqual(model.request["model"], "opus")
        XCTAssertEqual(mode.request["mode"], "acceptEdits", "set_permission_mode 应使用 CLI 取值")

        let texts = await writer.lineTexts()
        XCTAssertTrue(texts.contains(
            #"{"request":{"model":"opus","subtype":"set_model"},"request_id":"\#(model.requestID)","type":"control_request"}"# + "\n"))
        XCTAssertTrue(texts.contains(
            #"{"request":{"mode":"acceptEdits","subtype":"set_permission_mode"},"request_id":"\#(mode.requestID)","type":"control_request"}"# + "\n"))

        // 两个并发请求各自按 request_id 匹配：model 成功、permission_mode 失败。
        await channel.handle(.controlResponse(requestID: model.requestID,
                                              responseJSON: #"{"subtype":"success","request_id":"\#(model.requestID)"}"#))
        let modeHandled = await channel.handleControlResponse(
            requestID: mode.requestID,
            responseJSON: #"{"subtype":"error","request_id":"\#(mode.requestID)"}"#)
        XCTAssertFalse(modeHandled, "error 回执应返回 false")

        let modelOK = try await withTimeout { await modelTask.value }
        let modeOK = try await withTimeout { await modeTask.value }
        XCTAssertTrue(modelOK)
        XCTAssertFalse(modeOK, "error 回执应让等待方得到 false")
    }

    /// 无回执时超时返回 false（5 秒默认值的测试替身：50ms），且迟到的回执
    /// 不再匹配任何请求（返回 false），不崩溃。
    func testInterruptTimeoutReturnsFalse() async throws {
        let writer = RecordingWriter()
        let prompter = FakePrompter()
        let channel = makeChannel(writer: writer, requestTimeout: 0.05, prompter: prompter)

        let succeeded = try await withTimeout(.seconds(2)) { await channel.interrupt() }
        XCTAssertFalse(succeeded, "无回执时应在超时后返回 false")

        guard let sent = await writer.controlRequest(subtype: "interrupt") else {
            return XCTFail("应写出 interrupt control_request")
        }
        let late = await channel.handleControlResponse(
            requestID: sent.requestID,
            responseJSON: #"{"subtype":"success","request_id":"\#(sent.requestID)"}"#)
        XCTAssertFalse(late, "超时后迟到的回执不应匹配任何等待中的请求")
    }

    /// PermissionMode.cliValue 与设计文档 §6.5 的 --permission-mode 取值一致。
    func testPermissionModeCLIValues() {
        XCTAssertEqual(PermissionMode.ask.cliValue, "manual")
        XCTAssertEqual(PermissionMode.auto.cliValue, "auto")
        XCTAssertEqual(PermissionMode.acceptEdits.cliValue, "acceptEdits")
        XCTAssertEqual(PermissionMode.bypass.cliValue, "bypassPermissions")
    }
}
