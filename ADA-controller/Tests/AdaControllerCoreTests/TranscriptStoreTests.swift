// TranscriptStoreTests.swift
// 会话转录落盘存储（TranscriptStore）的契约测试。
//
// 覆盖：
// - save/load 无损往返，包含 ChatMessage.Kind 的全部 7 个分支与 UsageSummary；
// - 目录 0700、会话文件 0600，文件名是小写 UUID；
// - 已存在目录在 init 时被收紧为 0700；
// - list() 按 updatedAt 降序、createdAt 降序、id 字符串升序排序；
// - 损坏的 .json、非 .json 扩展名与隐藏文件被 list() 跳过；
// - load 缺失抛 .notFound，损坏文件抛 .readFailed；
// - delete 幂等（重复删除不抛错）；
// - JSON 使用 .sortedKeys + ISO8601 日期（updatedAt 以 ISO 字符串落盘）。
//
// 所有时间戳使用整秒基准：ISO8601 编码不含小数秒，整秒往返后 Date 完全相等。

import Foundation
import XCTest
@testable import AdaControllerCore

final class TranscriptStoreTests: XCTestCase {

    // MARK: - 测试支撑

    /// 基准时间：整秒构造，保证 ISO8601（秒级）编码往返后完全一致。
    private let baseTime = Date(timeIntervalSince1970: 1_800_000_000)

    /// 读取文件/目录的 POSIX 权限位（例如 0o600）。
    private func posixPermissions(of url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
    }

    /// 构造一个字段齐全的会话（可选覆盖）。
    private func makeSession(id: UUID = UUID(),
                             title: String = "测试会话",
                             createdAt: Date,
                             updatedAt: Date,
                             messages: [ChatMessage] = [],
                             claudeSessionID: String? = nil,
                             usage: UsageSummary? = nil,
                             boundMachines: [String] = [],
                             directBindings: [String: UUID] = [:]) -> ChatSession {
        ChatSession(id: id,
                    claudeSessionID: claudeSessionID,
                    title: title,
                    createdAt: createdAt,
                    updatedAt: updatedAt,
                    messages: messages,
                    usage: usage,
                    boundMachines: boundMachines,
                    directBindings: directBindings)
    }

    /// 在临时目录内的 sessions/ 子目录创建 store 并执行测试主体；
    /// 结束后删除整个临时目录。
    private func withTempStore(_ body: (URL, TranscriptStore) throws -> Void) throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("sessions", isDirectory: true)
        let store = TranscriptStore(directory: dir)
        try body(dir, store)
    }

    // MARK: - 往返与权限

    func testSaveLoadRoundTripsAllMessageKindsAndPermissions() throws {
        try withTempStore { dir, store in
            let t = baseTime
            // 覆盖 Kind 的每个分支；toolResult 的 durationMs 同时覆盖 nil 与非 nil。
            let messages: [ChatMessage] = [
                ChatMessage(kind: .user(text: "列一下 win-pc 的进程"), timestamp: t),
                ChatMessage(kind: .assistant(text: "好的，我来执行。"), timestamp: t.addingTimeInterval(1)),
                ChatMessage(kind: .thinking(text: "先调用远程工具"), timestamp: t.addingTimeInterval(2)),
                ChatMessage(kind: .toolUse(id: "toolu_1", name: "remote_exec",
                                          inputJSON: "{\"cmd\":\"ps\"}"), timestamp: t.addingTimeInterval(3)),
                ChatMessage(kind: .toolResult(id: "toolu_1", name: "remote_exec",
                                             output: "PID USER", isError: false, durationMs: nil),
                            timestamp: t.addingTimeInterval(4)),
                ChatMessage(kind: .toolResult(id: "toolu_2", name: "remote_exec",
                                             output: "命令失败", isError: true, durationMs: 150),
                            timestamp: t.addingTimeInterval(5)),
                ChatMessage(kind: .system(text: "会话已初始化"), timestamp: t.addingTimeInterval(6)),
                ChatMessage(kind: .result(summary: "完成", costUSD: 0.0123,
                                         durationMs: 1500, isError: false),
                            timestamp: t.addingTimeInterval(7)),
            ]
            let usage = UsageSummary(lastCostUSD: 0.0123, lastDurationMs: 1500,
                                     lastSessionID: "claude-sess-1")
            let session = makeSession(title: "全部消息分支",
                                      createdAt: t,
                                      updatedAt: t.addingTimeInterval(60),
                                      messages: messages,
                                      claudeSessionID: "claude-sess-1",
                                      usage: usage,
                                      boundMachines: [" win-pc ", "mac-mini", "win-pc"])
            try store.save(session)

            // 目录 0700；文件名为小写 UUID、权限 0600。
            XCTAssertEqual(try posixPermissions(of: dir) & 0o777, 0o700,
                           "sessions 目录权限应为 0700")
            let fileURL = dir.appendingPathComponent(
                "\(session.id.uuidString.lowercased()).json")
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path),
                          "会话文件应按小写 UUID 命名")
            XCTAssertEqual(try posixPermissions(of: fileURL) & 0o777, 0o600,
                           "会话文件权限应为 0600")

            // 无损往返：save 不改写 updatedAt，加载结果与保存值完全相等。
            let loaded = try store.load(id: session.id)
            XCTAssertEqual(loaded, session)
            XCTAssertEqual(loaded.boundMachines, ["win-pc", "mac-mini"],
                           "会话绑定主机应无损往返")
            XCTAssertFalse(loaded.isLocalSession)
            XCTAssertEqual(loaded.updatedAt, session.updatedAt,
                           "save 不得修改调用方设置的 updatedAt")
            XCTAssertEqual(store.list(), [session])
        }
    }

    /// 旧版本转录没有 boundMachines 字段：仍可解码，并 fail closed 为本机会话。
    func testLegacySessionWithoutBoundMachinesDecodesAsLocal() throws {
        try withTempStore { dir, store in
            let id = UUID()
            let iso = ISO8601DateFormatter()
            let created = iso.string(from: baseTime)
            let updated = iso.string(from: baseTime.addingTimeInterval(30))
            let json = """
            {"id":"\(id.uuidString)","title":"旧会话","createdAt":"\(created)",\
            "updatedAt":"\(updated)","messages":[]}
            """
            let fileURL = dir.appendingPathComponent(
                "\(id.uuidString.lowercased()).json")
            try Data(json.utf8).write(to: fileURL)

            let loaded = try store.load(id: id)
            XCTAssertEqual(loaded.title, "旧会话")
            XCTAssertEqual(loaded.messages, [])
            XCTAssertEqual(loaded.boundMachines, [],
                           "缺少 boundMachines 的旧转录应默认本机会话")
            XCTAssertEqual(loaded.directBindings, [:],
                           "缺少 directBindings 的旧转录不得凭空获得直连身份")
            XCTAssertTrue(loaded.isLocalSession,
                          "旧转录升级后不得默认获得远端操作能力")
        }
    }

    /// 直连绑定按“机器名 → 稳定 UUID”落盘并原样恢复。
    func testDirectBindingsRoundTripPreservesUUID() throws {
        try withTempStore { _, store in
            let directID = UUID()
            let session = makeSession(createdAt: baseTime,
                                      updatedAt: baseTime,
                                      boundMachines: ["vps"],
                                      directBindings: ["vps": directID])
            try store.save(session)

            let loaded = try store.load(id: session.id)
            XCTAssertEqual(loaded.boundMachines, ["vps"])
            XCTAssertEqual(loaded.directBindings, ["vps": directID],
                           "恢复会话必须保留同一台直连机器的 UUID")
        }
    }

    func testEncodedJSONUsesISO8601DatesAndSortedKeys() throws {
        try withTempStore { dir, store in
            let session = makeSession(createdAt: baseTime,
                                      updatedAt: baseTime.addingTimeInterval(30))
            try store.save(session)

            let fileURL = dir.appendingPathComponent(
                "\(session.id.uuidString.lowercased()).json")
            let text = try String(contentsOf: fileURL, encoding: .utf8)
            let object = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                "会话文件应为 JSON 对象")

            // 日期必须是 ISO8601 字符串（而不是默认的 timeIntervalSinceReferenceDate 数字）。
            let iso = ISO8601DateFormatter()
            XCTAssertEqual(object["updatedAt"] as? String, iso.string(from: session.updatedAt),
                           "updatedAt 应以 ISO8601 字符串落盘")
            XCTAssertEqual(object["createdAt"] as? String, iso.string(from: session.createdAt),
                           "createdAt 应以 ISO8601 字符串落盘")

            // .sortedKeys：键在原始 JSON 文本中按字典序排列
            // （JSONSerialization 的字典不保留顺序，必须检查原始文本）。
            let keyOrder = ["createdAt", "id", "messages", "title", "updatedAt"]
            var previousRange: Range<String.Index>?
            for key in keyOrder {
                let range = try XCTUnwrap(text.range(of: "\"\(key)\""),
                                          "JSON 应包含键 \(key)")
                if let previousRange {
                    XCTAssertLessThan(previousRange.lowerBound, range.lowerBound,
                                      "JSON 键应按字典序排列（\(key) 位置错误）")
                }
                previousRange = range
            }
        }
    }

    func testInitCreatesMissingDirectoryWith0700() throws {
        try withTempStore { dir, _ in
            XCTAssertEqual(try posixPermissions(of: dir) & 0o777, 0o700,
                           "init 应创建 0700 的 sessions 目录")
        }
    }

    func testInitTightensExistingDirectoryPermissions() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("sessions", isDirectory: true)
        // 模拟历史遗留或人为创建导致的过宽权限（0755）。
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755])

        _ = TranscriptStore(directory: dir)

        XCTAssertEqual(try posixPermissions(of: dir) & 0o777, 0o700,
                       "init 应把已存在目录的权限收紧为 0700")
    }

    // MARK: - 排序

    func testListSortsByUpdatedAtThenCreatedAtThenIDDescending() throws {
        try withTempStore { _, store in
            let t = baseTime
            let idA = try XCTUnwrap(UUID(uuidString: "11111111-1111-1111-1111-111111111111"))
            let idB = try XCTUnwrap(UUID(uuidString: "22222222-2222-2222-2222-222222222222"))
            let idC = try XCTUnwrap(UUID(uuidString: "33333333-3333-3333-3333-333333333333"))
            let idD = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-00000000000d"))
            let idE = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-00000000000a"))

            // C 的 updatedAt 最新，排第一。
            let c = makeSession(id: idC, title: "C", createdAt: t,
                                updatedAt: t.addingTimeInterval(300))
            // A/B/D/E 的 updatedAt 相同：A、B 用 createdAt 区分；D、E 连 createdAt
            // 都相同，按 id 字符串升序（E 的 ...000A < D 的 ...000D）。
            let a = makeSession(id: idA, title: "A", createdAt: t.addingTimeInterval(20),
                                updatedAt: t.addingTimeInterval(200))
            let b = makeSession(id: idB, title: "B", createdAt: t.addingTimeInterval(10),
                                updatedAt: t.addingTimeInterval(200))
            let d = makeSession(id: idD, title: "D", createdAt: t.addingTimeInterval(5),
                                updatedAt: t.addingTimeInterval(200))
            let e = makeSession(id: idE, title: "E", createdAt: t.addingTimeInterval(5),
                                updatedAt: t.addingTimeInterval(200))

            // 打乱写入顺序，排序结果不应依赖目录枚举顺序。
            for session in [b, d, a, c, e] {
                try store.save(session)
            }

            let listedIDs = store.list().map(\.id)
            XCTAssertEqual(listedIDs, [idC, idA, idB, idE, idD],
                           "list() 应按 updatedAt 降序、createdAt 降序、id 升序排序")
        }
    }

    // MARK: - 跳过损坏与隐藏文件

    func testListSkipsCorruptHiddenAndNonJSONFiles() throws {
        try withTempStore { dir, store in
            let valid = makeSession(title: "有效会话", createdAt: baseTime,
                                    updatedAt: baseTime)
            try store.save(valid)

            // 损坏的可见 .json 文件：非 JSON 内容，list() 必须跳过而不抛错。
            let corruptURL = dir.appendingPathComponent(
                "\(UUID().uuidString.lowercased()).json")
            try Data("这不是 JSON".utf8).write(to: corruptURL)

            // 非 .json 扩展名：忽略。
            try Data("not json".utf8).write(to: dir.appendingPathComponent("notes.txt"))

            // 隐藏文件：即使内容是合法会话也必须跳过。
            let savedURL = dir.appendingPathComponent(
                "\(valid.id.uuidString.lowercased()).json")
            try FileManager.default.copyItem(
                at: savedURL, to: dir.appendingPathComponent(".hidden.json"))

            XCTAssertEqual(store.list().map(\.id), [valid.id],
                           "list() 只应返回有效的可见 .json 会话文件")
        }
    }

    // MARK: - 缺失、损坏与删除

    func testLoadMissingThrowsNotFound() throws {
        try withTempStore { _, store in
            let missingID = UUID()
            XCTAssertThrowsError(try store.load(id: missingID)) { error in
                guard let storeError = error as? TranscriptStoreError,
                      case .notFound(let id) = storeError else {
                    return XCTFail("期望 TranscriptStoreError.notFound，实际：\(error)")
                }
                XCTAssertEqual(id, missingID)
            }
        }
    }

    func testLoadCorruptFileThrowsReadFailed() throws {
        try withTempStore { dir, store in
            let id = UUID()
            let url = dir.appendingPathComponent("\(id.uuidString.lowercased()).json")
            try Data("{ broken".utf8).write(to: url)

            XCTAssertThrowsError(try store.load(id: id)) { error in
                guard let storeError = error as? TranscriptStoreError,
                      case .readFailed(let message) = storeError else {
                    return XCTFail("期望 TranscriptStoreError.readFailed，实际：\(error)")
                }
                XCTAssertTrue(message.contains("JSON"),
                              "解析失败的错误信息应指明 JSON：\(message)")
            }
        }
    }

    func testDeleteRemovesFileAndIsIdempotent() throws {
        try withTempStore { dir, store in
            let session = makeSession(createdAt: baseTime, updatedAt: baseTime)
            try store.save(session)
            let fileURL = dir.appendingPathComponent(
                "\(session.id.uuidString.lowercased()).json")
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

            try store.delete(id: session.id)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path),
                           "delete 应移除会话文件")
            XCTAssertTrue(store.list().isEmpty)

            // 幂等：文件已不存在时再次删除不抛错。
            XCTAssertNoThrow(try store.delete(id: session.id))
            XCTAssertThrowsError(try store.load(id: session.id)) { error in
                guard let storeError = error as? TranscriptStoreError,
                      case .notFound = storeError else {
                    return XCTFail("删除后加载应抛 .notFound，实际：\(error)")
                }
            }
        }
    }
}
