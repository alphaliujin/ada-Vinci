// ClaudeProcessServiceTests.swift
// ClaudeProcessService 的契约测试（设计文档 §6.5 的进程生命周期与事件流），
// 以及 LineSplitter / JSONLineCodec 的单元测试。
//
// 覆盖：
// - 启动后事件流：starting → running 状态、init sessionID、assistant 文本事件；
// - send：仅运行中写入 stdin，脚本把收到的行回写到文件，逐字节断言 NDJSON；
// - 进程自然退出：发出且只发出一次 .stopped(exitCode: 0)；
// - 子进程中途退出（exit 7）：.stopped 只发一次，之后 send/stop 仍是安全空操作；
// - can_use_tool 请求后进程退出：未决权限被 prompting.cancel 撤回（fail closed）；
// - 2MB stderr 不阻塞 stdout 事件；
// - 运行中重复 start：向调用方发出 .failed("进程已在运行") 且不打断原进程；
// - 控制命令（interrupt / set_model / set_permission_mode）返回 CLI 回执：
//   未运行时 false，CLI 回 success 时 true；
// - LineSplitter：跨块切行、CRLF 容忍、空行；
// - JSONLineCodec：sortedKeys + 结尾换行、往返解析、非法输入返回 nil。
//
// 全部子进程均为临时目录下的假 /bin/sh 脚本（0700），用例结束即清理；
// 所有等待都套有界超时（waitUntil/withTimeout），实现缺陷会失败而不是卡死。

import Foundation
import XCTest
@testable import AdaControllerCore

// MARK: - 测试桩

/// 线程安全的同步事件记录器：onEvent 是同步闭包，直接记录避免任务调度带来的时序抖动。
private final class EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [ClaudeProcessEvent] = []

    /// 追加一个事件（可能来自任意线程）。
    func record(_ event: ClaudeProcessEvent) {
        lock.lock()
        storage.append(event)
        lock.unlock()
    }

    /// 当前已记录事件的快照。
    var events: [ClaudeProcessEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    /// 仅取状态变化序列，便于断言 starting → running → stopped 的顺序。
    var stateChanges: [ClaudeProcessState] {
        events.compactMap { event in
            if case .stateChanged(let state) = event {
                return state
            }
            return nil
        }
    }
}

/// 可编程的权限询问桩：支持按序返回预设决定，或挂起直到被撤回；
/// 记录被询问 / 被撤回的请求 id，用于断言 fail closed 路径。
private actor FakePrompter: PermissionPrompting {
    /// 尚未消费的预设决定；耗尽后回退为拒绝（fail closed）。
    private var decisions: [PermissionDecision]
    /// true 时 ask 挂起直到 cancel（用于验证进程退出撤回未决权限）。
    private let blocksUntilCancelled: Bool
    /// 挂起中的 ask：请求 id → 续体。
    private var pending: [String: CheckedContinuation<PermissionDecision, Never>] = [:]
    /// 被询问过的请求 id（按调用顺序）。
    private(set) var askedRequestIDs: [String] = []
    /// 被撤回的请求 id（按调用顺序）。
    private(set) var cancelledRequestIDs: [String] = []

    init(decisions: [PermissionDecision] = [], blocksUntilCancelled: Bool = false) {
        self.decisions = decisions
        self.blocksUntilCancelled = blocksUntilCancelled
    }

    func ask(_ request: PermissionRequest) async -> PermissionDecision {
        askedRequestIDs.append(request.id)
        if blocksUntilCancelled {
            // 归档在 actor 内注册；cancel 恰好 resume 一次。
            return await withCheckedContinuation { continuation in
                pending[request.id] = continuation
            }
        }
        guard !decisions.isEmpty else {
            return PermissionDecision(choice: .deny, message: "用户拒绝")
        }
        return decisions.removeFirst()
    }

    func cancel(_ requestID: String) async {
        cancelledRequestIDs.append(requestID)
        pending.removeValue(forKey: requestID)?.resume(
            returning: PermissionDecision(choice: .deny, message: "权限请求已撤回")
        )
    }
}

// MARK: - 测试

final class ClaudeProcessServiceTests: XCTestCase {

    /// 假脚本运行所需的最小环境（不继承测试进程环境，避免不确定因素）。
    private let testEnvironment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]

    /// 每个用例独立的临时目录；结束时删除。
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = try makeTempDir()
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: tempDir.path)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try super.tearDownWithError()
    }

    // MARK: - 辅助

    /// 在临时目录写入可执行的 /bin/sh 假 CLI 脚本。
    private func makeScript(_ body: String) throws -> URL {
        let url = tempDir.appendingPathComponent("fake-claude-\(UUID().uuidString).sh")
        try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: url.path)
        return url
    }

    /// 构造启动规格：脚本 + 最小环境 + 临时工作目录。
    private func makeSpec(script: URL) -> LaunchSpec {
        LaunchSpec(executable: script,
                   arguments: [],
                   environment: testEnvironment,
                   currentDirectory: tempDir)
    }

    /// 有界等待某个事件出现；超时返回 nil（调用方据此断言失败，不会挂起）。
    private func waitForEvent(_ recorder: EventRecorder,
                              timeout: Duration = .seconds(3),
                              matching predicate: @escaping @Sendable (ClaudeProcessEvent) -> Bool)
        async -> ClaudeProcessEvent? {
        let found = await waitUntil(timeout: timeout) {
            recorder.events.contains(where: predicate)
        }
        guard found else { return nil }
        return recorder.events.first(where: predicate)
    }

    /// 有界等待文件出现且非空；返回内容，超时返回 nil。
    private func waitForFile(_ url: URL, timeout: Duration = .seconds(3)) async -> Data? {
        let appeared = await waitUntil(timeout: timeout) {
            guard let data = try? Data(contentsOf: url) else { return false }
            return !data.isEmpty
        }
        guard appeared else { return nil }
        return try? Data(contentsOf: url)
    }

    /// 统计指定形态的状态变化次数（用于「恰好一次」断言）。
    private func stoppedCount(_ recorder: EventRecorder) -> Int {
        recorder.events.filter { event in
            if case .stateChanged(.stopped) = event { return true }
            return false
        }.count
    }

    // MARK: - 主流程

    /// 启动 → 事件流 → send 精确写入 → 第二轮事件 → 进程退出 → stop 返回。
    func testStartStreamsEventsSendAndStop() async throws {
        let outFile = tempDir.appendingPathComponent("sent.ndjson")
        let script = try makeScript("""
        echo '{"type":"system","subtype":"init","session_id":"sess-1"}'
        echo '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"first"}]}}'
        IFS= read -r line
        printf '%s\\n' "$line" > '\(outFile.path)'
        echo '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"second"}]}}'
        echo '{"type":"result","subtype":"success","result":"done","session_id":"sess-1"}'
        """)

        let recorder = EventRecorder()
        let prompter = FakePrompter()
        let service = ClaudeProcessService(prompting: prompter)

        await service.start(makeSpec(script: script), onEvent: { recorder.record($0) })

        let running = await waitForEvent(recorder) { event in
            if case .stateChanged(.running) = event { return true }
            return false
        }
        XCTAssertNotNil(running, "启动成功后应发出 running 状态")
        XCTAssertEqual(Array(recorder.stateChanges.prefix(2)), [.starting, .running],
                       "状态序列应以 starting → running 开始")

        let session = await waitForEvent(recorder) { $0 == .sessionID("sess-1") }
        XCTAssertNotNil(session, "init 事件应上报 sessionID")

        let first = await waitForEvent(recorder) { $0 == .item(.event(.assistantText("first"))) }
        XCTAssertNotNil(first, "第一条 assistant 文本应作为 item 事件送达")

        // send：脚本把 stdin 收到的行原样写回文件。
        // Swift Dictionary 每个实例的哈希种子不同，JSONSerialization 的键顺序
        // 因此不可逐字节复现；这里断言「单行 + 字段与值完全一致」的规范形式。
        await service.send(text: "你好", focusMachine: nil)
        let written = await waitForFile(outFile)
        let writtenLine = try XCTUnwrap(written, "应收到 send 写入的一行")
        XCTAssertEqual(writtenLine.last, 0x0A, "stdin 行应以换行结尾")
        XCTAssertEqual(writtenLine.filter { $0 == 0x0A }.count, 1, "send 应恰好写一行")
        let writtenObject = try XCTUnwrap(
            JSONLineCodec.object(from: writtenLine), "写入内容应是合法的 JSON 对象")
        let expectedObject = UserTurnEncoder.messageObject(text: "你好", focusMachine: nil)
        let writtenCanonical = try JSONSerialization.data(withJSONObject: writtenObject,
                                                          options: [.sortedKeys])
        let expectedCanonical = try JSONSerialization.data(withJSONObject: expectedObject,
                                                           options: [.sortedKeys])
        XCTAssertEqual(writtenCanonical, expectedCanonical,
                       "stdin 应收到 UserTurnEncoder 精确编码的字段")

        let second = await waitForEvent(recorder) { $0 == .item(.event(.assistantText("second"))) }
        XCTAssertNotNil(second, "send 之后脚本应继续输出第二条 assistant 文本")

        let stopped = await waitForEvent(recorder) { event in
            if case .stateChanged(.stopped) = event { return true }
            return false
        }
        guard case .stateChanged(.stopped(let exitCode))? = stopped else {
            return XCTFail("进程退出应发出 stopped 状态")
        }
        XCTAssertEqual(exitCode, 0, "正常退出码应为 0")

        let sessionCount = recorder.events.filter { $0 == .sessionID("sess-1") }.count
        XCTAssertEqual(sessionCount, 1, "init 与 result 的同 id 应去重")

        try await withTimeout(.seconds(3)) { await service.stop() }
        XCTAssertEqual(stoppedCount(recorder), 1, "stopped 状态只应发出一次")
    }

    /// stop 关闭 stdin 后，脚本输出的最后一轮 assistant/result 必须被 pump
    /// 消费完再拆传输，不能丢在管道里。
    func testStopDrainsTailEventsBeforeTeardown() async throws {
        let script = try makeScript("""
        echo '{"type":"system","subtype":"init","session_id":"sess-tail"}'
        IFS= read -r line
        echo '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"tail"}]}}'
        echo '{"type":"result","subtype":"success","result":"done","session_id":"sess-tail"}'
        """)
        let recorder = EventRecorder()
        let service = ClaudeProcessService(prompting: FakePrompter())
        await service.start(makeSpec(script: script), onEvent: { recorder.record($0) })

        let running = await waitForEvent(recorder) { event in
            if case .stateChanged(.running) = event { return true }
            return false
        }
        XCTAssertNotNil(running, "启动成功后应发出 running 状态")

        try await withTimeout(.seconds(5)) { await service.stop() }

        XCTAssertTrue(recorder.events.contains(.item(.event(.assistantText("tail")))),
                      "停止时管道中的最后一条 assistant 文本不得丢失")
        let result = recorder.events.contains { event in
            guard case .item(.event(.result(_, let summary, _, _, _))) = event else { return false }
            return summary == "done"
        }
        XCTAssertTrue(result, "停止时管道中的 result 事件不得丢失")
    }

    /// 子进程中途退出（exit 7）：stopped 恰好一次，之后 send/stop 安全。
    func testChildExitMidTurnEmitsStoppedOnceAndHandlersSurvive() async throws {
        let script = try makeScript("""
        echo '{"type":"system","subtype":"init","session_id":"sess-2"}'
        echo '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"partial"}]}}'
        exit 7
        """)

        let recorder = EventRecorder()
        let service = ClaudeProcessService(prompting: FakePrompter())
        await service.start(makeSpec(script: script), onEvent: { recorder.record($0) })

        let stopped = await waitForEvent(recorder) { event in
            if case .stateChanged(.stopped) = event { return true }
            return false
        }
        guard case .stateChanged(.stopped(let exitCode))? = stopped else {
            return XCTFail("子进程退出应发出 stopped 状态")
        }
        XCTAssertEqual(exitCode, 7)

        // 进程已退出：send 是安全空操作，事件处理器不得崩溃。
        await service.send(text: "after-exit", focusMachine: nil)
        let state = await service.state
        XCTAssertEqual(state, .stopped(exitCode: 7))

        try await withTimeout(.seconds(3)) { await service.stop() }
        XCTAssertEqual(stoppedCount(recorder), 1, "stopped 状态只应发出一次")
    }

    /// can_use_tool 请求后进程退出：未决权限以 cancel 撤回（fail closed）。
    func testPermissionRequestCancelledWhenProcessExits() async throws {
        let script = try makeScript("""
        echo '{"type":"control_request","request_id":"req-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"},"tool_use_id":"toolu_1"}}'
        sleep 0.5
        exit 0
        """)

        let recorder = EventRecorder()
        let prompter = FakePrompter(blocksUntilCancelled: true)
        let service = ClaudeProcessService(prompting: prompter)
        await service.start(makeSpec(script: script), onEvent: { recorder.record($0) })

        let asked = await waitUntil(timeout: .seconds(3)) {
            await prompter.askedRequestIDs.contains("req-1")
        }
        XCTAssertTrue(asked, "can_use_tool 应到达权限询问实现")

        let stopped = await waitForEvent(recorder, timeout: .seconds(5)) { event in
            if case .stateChanged(.stopped) = event { return true }
            return false
        }
        XCTAssertNotNil(stopped, "脚本退出后应发出 stopped 状态")

        let cancelled = await waitUntil(timeout: .seconds(3)) {
            await prompter.cancelledRequestIDs.contains("req-1")
        }
        XCTAssertTrue(cancelled, "进程退出时应撤回未决权限请求（fail closed）")

        try await withTimeout(.seconds(3)) { await service.stop() }
    }

    /// 子进程向 stderr 写 2MB：不得阻塞 stdout 事件。
    func testLargeStderrDoesNotBlockStdoutEvents() async throws {
        let script = try makeScript("""
        /usr/bin/head -c 2097152 /dev/zero >&2
        echo '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"after-stderr"}]}}'
        exit 0
        """)

        let recorder = EventRecorder()
        let service = ClaudeProcessService(prompting: FakePrompter())
        await service.start(makeSpec(script: script), onEvent: { recorder.record($0) })

        let event = await waitForEvent(recorder, timeout: .seconds(5)) {
            $0 == .item(.event(.assistantText("after-stderr")))
        }
        XCTAssertNotNil(event, "2MB stderr 不应阻塞 stdout 事件")

        let stopped = await waitForEvent(recorder, timeout: .seconds(5)) { event in
            if case .stateChanged(.stopped) = event { return true }
            return false
        }
        XCTAssertNotNil(stopped)

        try await withTimeout(.seconds(3)) { await service.stop() }
    }

    /// 运行中重复 start：向第二次调用方发出 failed，但不打断已在运行的进程。
    func testSecondStartWhileRunningEmitsFailed() async throws {
        let script = try makeScript("""
        IFS= read -r line
        exit 0
        """)

        let firstRecorder = EventRecorder()
        let service = ClaudeProcessService(prompting: FakePrompter())
        await service.start(makeSpec(script: script), onEvent: { firstRecorder.record($0) })

        let running = await waitForEvent(firstRecorder) { event in
            if case .stateChanged(.running) = event { return true }
            return false
        }
        XCTAssertNotNil(running, "首个进程应进入 running")

        let secondRecorder = EventRecorder()
        await service.start(makeSpec(script: script), onEvent: { secondRecorder.record($0) })

        XCTAssertEqual(secondRecorder.events, [.stateChanged(.failed("进程已在运行"))],
                       "重复 start 应发出 failed 且不改变原进程")
        let state = await service.state
        XCTAssertEqual(state, .running, "原进程应保持运行")

        try await withTimeout(.seconds(8)) { await service.stop() }
    }

    /// 未运行（idle / 已退出）时，三个控制命令返回 false（失败结果不再被静默丢弃）。
    func testControlCommandsReturnFalseWhenNotRunning() async throws {
        let service = ClaudeProcessService(prompting: FakePrompter())

        let idleInterrupt = await service.interrupt()
        let idleModel = await service.setModel("opus")
        let idleMode = await service.setPermissionMode(.acceptEdits)
        XCTAssertFalse(idleInterrupt, "未启动时 interrupt 应返回 false")
        XCTAssertFalse(idleModel, "未启动时 set_model 应返回 false")
        XCTAssertFalse(idleMode, "未启动时 set_permission_mode 应返回 false")

        // 进程自然退出后同样返回 false。
        let script = try makeScript("exit 0")
        let recorder = EventRecorder()
        await service.start(makeSpec(script: script), onEvent: { recorder.record($0) })
        let stopped = await waitForEvent(recorder) { event in
            if case .stateChanged(.stopped) = event { return true }
            return false
        }
        XCTAssertNotNil(stopped, "脚本应立即退出")

        let afterExit = await service.interrupt()
        XCTAssertFalse(afterExit, "进程退出后 interrupt 应返回 false")
        try await withTimeout(.seconds(3)) { await service.stop() }
    }

    /// 三个控制命令把 CLI 的 success 回执原样返回为 true。
    /// 假 CLI 逐行读取 stdin 的 control_request，解析 request_id 后回写 success。
    func testControlCommandsReturnCLIAck() async throws {
        let script = try makeScript("""
        while IFS= read -r line; do
            id=$(printf '%s' "$line" | /usr/bin/sed -n 's/.*"request_id":"\\([^"]*\\)".*/\\1/p')
            printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s"}}\\n' "$id"
        done
        """)

        let recorder = EventRecorder()
        let service = ClaudeProcessService(prompting: FakePrompter(), interruptTimeout: 2)
        await service.start(makeSpec(script: script), onEvent: { recorder.record($0) })

        let interruptOK = try await withTimeout(.seconds(5)) { await service.interrupt() }
        XCTAssertTrue(interruptOK, "interrupt 应返回 CLI 的成功回执")
        let modelOK = try await withTimeout(.seconds(5)) { await service.setModel("opus") }
        XCTAssertTrue(modelOK, "set_model 应返回 CLI 的成功回执")
        let modeOK = try await withTimeout(.seconds(5)) {
            await service.setPermissionMode(.acceptEdits)
        }
        XCTAssertTrue(modeOK, "set_permission_mode 应返回 CLI 的成功回执")

        try await withTimeout(.seconds(5)) { await service.stop() }
    }

    /// 回归（Fix round 1）：会话 1 自然退出后立即重启，旧会话迟到的 stdout EOF
    /// 收尾不得拆除新会话的传输资源（pipe/流/pump 必须按会话代际隔离）。
    ///
    /// 时序构造：首个脚本把自己 stdout 的写端交给后台 sleep 持有 0.4 秒，
    /// 主脚本立即退出。于是 termination/stopped 先到、stdout EOF 后到，
    /// 测试在 EOF 之前完成重启——旧泵随后的 EOF 收尾必须因代际过期而静默返回。
    func testRestartAfterNaturalExitKeepsNewSessionEventsFlowing() async throws {
        let firstScript = try makeScript("""
        echo '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"first-session"}]}}'
        /bin/sleep 0.4 &
        exit 0
        """)
        let secondScript = try makeScript("""
        echo '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"second-session"}]}}'
        IFS= read -r line
        exit 0
        """)

        let firstRecorder = EventRecorder()
        let service = ClaudeProcessService(prompting: FakePrompter())
        await service.start(makeSpec(script: firstScript), onEvent: { firstRecorder.record($0) })

        let stopped = await waitForEvent(firstRecorder, timeout: .seconds(5)) { event in
            if case .stateChanged(.stopped) = event { return true }
            return false
        }
        XCTAssertNotNil(stopped, "首个会话应自然退出并发出 stopped")

        // 关键时序：收到 stopped 后立即重启。旧会话的 stdout 泵可能尚未执行
        // EOF 收尾，其迟到回调绝不能清理新会话的传输资源。
        let secondRecorder = EventRecorder()
        await service.start(makeSpec(script: secondScript), onEvent: { secondRecorder.record($0) })

        let event = await waitForEvent(secondRecorder, timeout: .seconds(5)) {
            $0 == .item(.event(.assistantText("second-session")))
        }
        XCTAssertNotNil(event, "重启后的新会话必须继续收到 stdout 事件（传输未被旧会话清空）")
        let state = await service.state
        XCTAssertEqual(state, .running, "新会话应保持运行")

        try await withTimeout(.seconds(5)) { await service.stop() }
        XCTAssertEqual(stoppedCount(firstRecorder), 1, "旧会话的 stopped 仍应恰好一次")
    }

    // MARK: - LineSplitter

    /// stop(expectedSession:) 只停止 start 返回的那个会话；旧 begin 的迟到
    /// 收尾不能误停已经启动的新会话。
    func testStopWithStaleSessionTokenDoesNotStopNewSession() async throws {
        let script = try makeScript("""
        echo '{"type":"system","subtype":"init","session_id":"sess-1"}'
        IFS= read -r line
        """)
        let service = ClaudeProcessService(prompting: FakePrompter())

        let firstRecorder = EventRecorder()
        let firstStart = await service.start(makeSpec(script: script),
                                             onEvent: { firstRecorder.record($0) })
        let firstToken = try XCTUnwrap(firstStart)
        try await withTimeout(.seconds(5)) { await service.stop() }

        let secondRecorder = EventRecorder()
        let secondStart = await service.start(makeSpec(script: script),
                                              onEvent: { secondRecorder.record($0) })
        let secondToken = try XCTUnwrap(secondStart)
        XCTAssertNotEqual(firstToken, secondToken)

        await service.stop(expectedSession: firstToken)
        let state = await service.state
        XCTAssertEqual(state, .running, "旧 token 的 stop 不得停掉新会话")

        try await withTimeout(.seconds(5)) { await service.stop() }
    }

    /// 单行超过上限时丢弃缓冲并标记 overflowed，调用方据此终止会话，
    /// 无换行字节流不能撑爆内存。
    func testLineSplitterCapsUnterminatedLine() {
        var splitter = LineSplitter(maxLineBytes: 8)
        XCTAssertEqual(splitter.append(Data("12345678".utf8)), [])
        XCTAssertFalse(splitter.overflowed)
        XCTAssertEqual(splitter.append(Data("9".utf8)), [])
        XCTAssertTrue(splitter.overflowed)
        XCTAssertEqual(splitter.append(Data("\nnext\n".utf8)), [],
                       "超限后不再接收数据")
    }

    /// 跨块切行：残余留在内部，完整行按序返回。
    func testLineSplitterSplitsAcrossChunks() {
        var splitter = LineSplitter()

        XCTAssertEqual(splitter.append(Data("par".utf8)), [], "不完整行不应返回")

        let first = splitter.append(Data("tial\nsecond\n".utf8))
        XCTAssertEqual(first, [Data("partial".utf8), Data("second".utf8)])

        XCTAssertEqual(splitter.append(Data("\n".utf8)), [Data()], "空行应返回空 Data")
    }

    /// CRLF 容忍：行尾 \r\n 去掉 \r；连续换行产出空行。
    func testLineSplitterHandlesCRLFAndEmptyLines() {
        var splitter = LineSplitter()

        let lines = splitter.append(Data("a\r\n\r\nb\n".utf8))

        XCTAssertEqual(lines, [Data("a".utf8), Data(), Data("b".utf8)])
    }

    // MARK: - JSONLineCodec

    /// 编码为 sortedKeys + 结尾换行的一行；可往返解析。
    func testJSONLineCodecRoundTrip() throws {
        let object: [String: Any] = ["b": 2, "a": "x"]

        let line = try JSONLineCodec.line(object)
        XCTAssertEqual(String(decoding: line, as: UTF8.self), "{\"a\":\"x\",\"b\":2}\n",
                       "应为紧凑 + 键排序 + 结尾换行")

        let decoded = JSONLineCodec.object(from: line)
        XCTAssertEqual(decoded?["a"] as? String, "x")
        XCTAssertEqual(decoded?["b"] as? Int, 2)
    }

    /// 非法输入解析失败返回 nil（不抛错）。
    func testJSONLineCodecReturnsNilForInvalidInput() {
        XCTAssertNil(JSONLineCodec.object(from: Data("not json".utf8)))
        XCTAssertNil(JSONLineCodec.object(from: Data("[]".utf8)), "顶层数组不是对象")
    }
}
