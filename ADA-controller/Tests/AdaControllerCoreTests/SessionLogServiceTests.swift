// SessionLogServiceTests.swift
// 会话日志服务：目录/文件命名、log.md、字节计数、自动/手动轮转、
// 恢复会话续写最新分片与退出 flush。

import XCTest
@testable import AdaControllerCore

@MainActor
final class SessionLogServiceTests: XCTestCase {

    private final class MutableClock {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    private func date(_ hour: Int, _ minute: Int, _ second: Int,
                      year: Int = 2026, month: Int = 12, day: Int = 15) -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        components.timeZone = .current
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: components)!
    }

    private func withTempDir(_ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ada-session-log-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(dir.resolvingSymlinksInPath())
    }

    private func makeService(clock: MutableClock) -> SessionLogService {
        SessionLogService(clock: { clock.now }, startTimer: false)
    }

    /// 比较文件 URL 时忽略 macOS 的 /var 与 /private/var 别名。
    private func sameFileURL(_ lhs: URL?, _ rhs: URL?) -> Bool {
        guard let lhs, let rhs else { return false }
        func normalize(_ url: URL) -> String {
            let path = url.standardizedFileURL.path
            return path.hasPrefix("/private/")
                ? String(path.dropFirst("/private".count)) : path
        }
        return normalize(lhs) == normalize(rhs)
    }

    private func makeSession(createdAt: Date, title: String = "新会话",
                             boundMachines: [String] = [],
                             sessionLogDirectory: String? = nil) -> ChatSession {
        ChatSession(title: title, createdAt: createdAt, updatedAt: createdAt,
                    messages: [], boundMachines: boundMachines,
                    sessionLogDirectory: sessionLogDirectory)
    }

    // MARK: - 禁用与初始化

    func testEmptyPathDisablesLogging() throws {
        try withTempDir { root in
            let clock = MutableClock(date(16, 30, 0))
            let service = makeService(clock: clock)
            service.beginSession(makeSession(createdAt: date(16, 0, 0)), logPath: "   ")
            XCTAssertFalse(service.isActive)
            XCTAssertNil(service.directoryName)
            XCTAssertEqual(service.currentFileSize, 0)
            service.append(ChatMessage(kind: .user(text: "hi"), timestamp: clock.now),
                           title: "新会话", boundMachines: [])
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 0)
        }
    }

    func testBeginCreatesTimestampDirectoryLogMDAndInitialSessionFile() throws {
        try withTempDir { root in
            let clock = MutableClock(date(16, 30, 5))
            let service = makeService(clock: clock)
            let session = makeSession(createdAt: date(16, 0, 0))
            service.beginSession(session, logPath: root.path)
            defer { service.shutdown() }

            XCTAssertTrue(service.isActive)
            XCTAssertEqual(service.directoryName, "20261215-160000")
            let dir = root.appendingPathComponent("20261215-160000", isDirectory: true)
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path))

            let logMD = try String(contentsOf: dir.appendingPathComponent("log.md"),
                                   encoding: .utf8)
            XCTAssertTrue(logMD.contains("- 会话发起时间：2026-12-15 16:00:00"), logMD)
            XCTAssertTrue(logMD.contains("- 最后一次修改时间：2026-12-15 16:30:05"), logMD)
            XCTAssertTrue(logMD.contains("- 会话名称：新会话"), logMD)
            XCTAssertTrue(logMD.contains("- 会话绑定主机：本机会话"), logMD)

            let initial = dir.appendingPathComponent("session-12-15-16-00-00.md")
            XCTAssertTrue(FileManager.default.fileExists(atPath: initial.path))
            XCTAssertEqual(service.currentFileURL?.lastPathComponent, "session-12-15-16-00-00.md")
            XCTAssertEqual(service.currentFileSize, 0)
        }
    }

    func testDirectoryNameCollisionGetsSuffix() throws {
        try withTempDir { root in
            let session = makeSession(createdAt: date(16, 0, 0))
            let existing = root.appendingPathComponent("20261215-160000", isDirectory: true)
            try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
            let clock = MutableClock(date(16, 30, 0))
            let service = makeService(clock: clock)
            service.beginSession(session, logPath: root.path)
            defer { service.shutdown() }
            XCTAssertEqual(service.directoryName, "20261215-160000-2")
        }
    }

    // MARK: - 追加与元数据

    func testAppendWritesMarkdownUpdatesSizeAndLogMD() throws {
        try withTempDir { root in
            let clock = MutableClock(date(16, 30, 0))
            let service = makeService(clock: clock)
            let session = makeSession(createdAt: date(16, 0, 0),
                                      boundMachines: ["WIN-LA874NJ8C95（10.67.58.241）"])
            service.beginSession(session, logPath: root.path)
            defer { service.shutdown() }
            guard let fileURL = service.currentFileURL,
                  let dir = fileURL.deletingLastPathComponent() as URL? else {
                return XCTFail("缺少当前分片路径")
            }

            clock.now = date(16, 30, 5)
            let user = ChatMessage(kind: .user(text: "你好"), timestamp: clock.now)
            service.append(user, title: "新会话", boundMachines: session.boundMachines)
            let firstSize = service.currentFileSize
            XCTAssertGreaterThan(firstSize, 0)
            XCTAssertEqual(Int64(try Data(contentsOf: fileURL).count), firstSize)
            var text = try String(contentsOf: fileURL, encoding: .utf8)
            XCTAssertTrue(text.contains("## 用户消息 · 2026-12-15 16:30:05"), text)
            XCTAssertTrue(text.contains("你好"), text)

            clock.now = date(16, 30, 9)
            let assistant = ChatMessage(kind: .assistant(text: "回复"), timestamp: clock.now)
            service.append(assistant, title: "新标题", boundMachines: session.boundMachines)
            XCTAssertGreaterThan(service.currentFileSize, firstSize)
            XCTAssertEqual(Int64(try Data(contentsOf: fileURL).count), service.currentFileSize)
            text = try String(contentsOf: fileURL, encoding: .utf8)
            XCTAssertTrue(text.contains("## 助手消息 · 2026-12-15 16:30:09"), text)

            let logMD = try String(contentsOf: dir.appendingPathComponent("log.md"),
                                   encoding: .utf8)
            XCTAssertTrue(logMD.contains("- 最后一次修改时间：2026-12-15 16:30:09"), logMD)
            XCTAssertTrue(logMD.contains("- 会话名称：新标题"), logMD)
            XCTAssertTrue(logMD.contains("WIN-LA874NJ8C95（10.67.58.241）"), logMD)

            // 更新标题立即刷新 log.md，且不改写分片。
            clock.now = date(16, 31, 0)
            service.updateTitle("手动改名", boundMachines: ["mac"])
            let updated = try String(contentsOf: dir.appendingPathComponent("log.md"),
                                     encoding: .utf8)
            XCTAssertTrue(updated.contains("- 会话名称：手动改名"), updated)
            XCTAssertTrue(updated.contains("- 会话绑定主机：mac"), updated)
            XCTAssertEqual(Int64(try Data(contentsOf: fileURL).count), service.currentFileSize)
        }
    }

    // MARK: - 自动轮转

    func testAutoRotationRequiresOver32KBIdleMinuteAndNotBusy() throws {
        try withTempDir { root in
            let dirName = "20261215-160000"
            let dir = root.appendingPathComponent(dirName, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let fileURL = dir.appendingPathComponent("session-12-15-16-00-00.md")
            try Data(repeating: 0x78, count: Int(SessionLogService.maxSessionFileBytes))
                .write(to: fileURL)

            let clock = MutableClock(date(16, 30, 0))
            try FileManager.default.setAttributes([.modificationDate: clock.now],
                                                  ofItemAtPath: fileURL.path)
            let service = makeService(clock: clock)
            let session = makeSession(createdAt: date(16, 0, 0),
                                      sessionLogDirectory: dirName)
            service.beginSession(session, logPath: root.path)
            defer { service.shutdown() }
            XCTAssertEqual(service.currentFileSize, SessionLogService.maxSessionFileBytes)

            // 恰好 32KB + 空闲 61s：不满足「超过」不轮转。
            clock.now = date(16, 31, 1)
            service.checkForRotation()
            XCTAssertTrue(sameFileURL(service.currentFileURL, fileURL))

            // 追加一条使其超过 32KB，立即检查不轮转（刚刚有内容）。
            service.append(ChatMessage(kind: .system(text: "x"), timestamp: clock.now),
                           title: "新会话", boundMachines: [])
            XCTAssertGreaterThan(service.currentFileSize, SessionLogService.maxSessionFileBytes)
            XCTAssertTrue(sameFileURL(service.currentFileURL, fileURL))
            service.checkForRotation()
            XCTAssertTrue(sameFileURL(service.currentFileURL, fileURL))

            // 空闲 61s 但 AI 忙碌：不轮转。
            clock.now = date(16, 32, 2)
            service.setTurnActive(true)
            service.checkForRotation()
            XCTAssertTrue(sameFileURL(service.currentFileURL, fileURL))

            // 空闲 61s 且空闲：轮转，旧内容不变，新分片从 0 开始。
            service.setTurnActive(false)
            service.checkForRotation()
            XCTAssertFalse(sameFileURL(service.currentFileURL, fileURL))
            XCTAssertEqual(service.currentFileSize, 0)
            XCTAssertEqual(try Data(contentsOf: fileURL).count,
                           Int(SessionLogService.maxSessionFileBytes) + (try appendedSize(
                            kind: .system(text: "x"), at: date(16, 31, 1))))
            let newURL = try XCTUnwrap(service.currentFileURL)
            XCTAssertEqual(newURL.lastPathComponent, "session-12-15-16-32-02.md")
            XCTAssertTrue(sameFileURL(newURL.deletingLastPathComponent(), dir))
        }
    }

    private func appendedSize(kind: ChatMessage.Kind, at date: Date) throws -> Int {
        let entry = try XCTUnwrap(SessionLogMarkdown.entry(
            for: ChatMessage(kind: kind, timestamp: date)))
        return Data(entry.utf8).count
    }

    func testSizeLimitIs400KB() {
        XCTAssertEqual(SessionLogService.maxSessionFileBytes, 400 * 1024)
    }

    func testThinkingMessagesAreNotWritten() throws {
        try withTempDir { root in
            let clock = MutableClock(date(16, 30, 0))
            let service = makeService(clock: clock)
            service.beginSession(makeSession(createdAt: date(16, 0, 0)), logPath: root.path)
            defer { service.shutdown() }
            let fileURL = try XCTUnwrap(service.currentFileURL)
            let dir = fileURL.deletingLastPathComponent()

            service.append(ChatMessage(kind: .thinking(text: "内部思考"), timestamp: clock.now),
                           title: "新会话", boundMachines: [])
            XCTAssertEqual(service.currentFileSize, 0)
            XCTAssertEqual(try Data(contentsOf: fileURL).count, 0)
            let logMD = try String(contentsOf: dir.appendingPathComponent("log.md"),
                                   encoding: .utf8)
            XCTAssertTrue(logMD.contains("- 最后一次修改时间：2026-12-15 16:30:00"), logMD)

            service.append(ChatMessage(kind: .assistant(text: "正式回复"), timestamp: clock.now),
                           title: "新会话", boundMachines: [])
            let text = try String(contentsOf: fileURL, encoding: .utf8)
            XCTAssertFalse(text.contains("内部思考"), text)
            XCTAssertTrue(text.contains("正式回复"), text)
        }
    }

    // MARK: - 手动轮转与冲突

    func testManualRotateCreatesNewFileAndOnlyNewContentGoesThere() throws {
        try withTempDir { root in
            let clock = MutableClock(date(16, 30, 0))
            let service = makeService(clock: clock)
            service.beginSession(makeSession(createdAt: date(16, 0, 0)), logPath: root.path)
            defer { service.shutdown() }

            service.append(ChatMessage(kind: .user(text: "第一段"), timestamp: clock.now),
                           title: "新会话", boundMachines: [])
            let oldURL = try XCTUnwrap(service.currentFileURL)
            let oldData = try Data(contentsOf: oldURL)
            let oldSize = service.currentFileSize

            clock.now = date(16, 30, 20)
            service.manualRotate()
            XCTAssertNotEqual(service.currentFileURL, oldURL)
            XCTAssertEqual(service.currentFileSize, 0)
            XCTAssertEqual(try Data(contentsOf: oldURL), oldData)
            let newURL = try XCTUnwrap(service.currentFileURL)
            XCTAssertEqual(newURL.lastPathComponent, "session-12-15-16-30-20.md")
            XCTAssertNotEqual(oldSize, service.currentFileSize)

            clock.now = date(16, 30, 25)
            service.append(ChatMessage(kind: .assistant(text: "第二段"), timestamp: clock.now),
                           title: "新会话", boundMachines: [])
            XCTAssertEqual(try Data(contentsOf: oldURL), oldData,
                           "旧分片在轮转后不得再被修改")
            let newText = try String(contentsOf: newURL, encoding: .utf8)
            XCTAssertTrue(newText.contains("第二段"), newText)
            XCTAssertFalse(newText.contains("第一段"), newText)
        }
    }

    func testSameSecondRotationsGetUniqueSuffixes() throws {
        try withTempDir { root in
            let clock = MutableClock(date(16, 30, 5))
            let service = makeService(clock: clock)
            service.beginSession(makeSession(createdAt: clock.now), logPath: root.path)
            defer { service.shutdown() }
            XCTAssertEqual(service.currentFileURL?.lastPathComponent,
                           "session-12-15-16-30-05.md")
            service.manualRotate()
            XCTAssertEqual(service.currentFileURL?.lastPathComponent,
                           "session-12-15-16-30-05-2.md")
            service.manualRotate()
            XCTAssertEqual(service.currentFileURL?.lastPathComponent,
                           "session-12-15-16-30-05-3.md")
        }
    }

    // MARK: - 恢复会话与退出落盘

    func testResumePicksLatestSessionFileAndAppendsToIt() throws {
        try withTempDir { root in
            let dirName = "20261215-160000"
            let dir = root.appendingPathComponent(dirName, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let older = dir.appendingPathComponent("session-12-15-16-00-00.md")
            let newer = dir.appendingPathComponent("session-12-15-16-10-00.md")
            try Data("older\n".utf8).write(to: older)
            try Data("newer\n".utf8).write(to: newer)
            let oldDate = date(16, 5, 0)
            let newDate = date(16, 15, 0)
            try FileManager.default.setAttributes([.modificationDate: oldDate],
                                                  ofItemAtPath: older.path)
            try FileManager.default.setAttributes([.modificationDate: newDate],
                                                  ofItemAtPath: newer.path)

            let clock = MutableClock(date(16, 30, 0))
            let service = makeService(clock: clock)
            let session = makeSession(createdAt: date(16, 0, 0),
                                      sessionLogDirectory: dirName)
            service.beginSession(session, logPath: root.path)
            defer { service.shutdown() }
            XCTAssertTrue(sameFileURL(service.currentFileURL, newer))
            XCTAssertEqual(service.currentFileSize, Int64(Data("newer\n".utf8).count))

            service.append(ChatMessage(kind: .user(text: "继续"), timestamp: clock.now),
                           title: "新会话", boundMachines: [])
            let olderText = try String(contentsOf: older, encoding: .utf8)
            XCTAssertEqual(olderText, "older\n", "旧分片不应被修改")
            let newerText = try String(contentsOf: newer, encoding: .utf8)
            XCTAssertTrue(newerText.hasPrefix("newer\n"), newerText)
            XCTAssertTrue(newerText.contains("继续"), newerText)
            XCTAssertTrue(sameFileURL(service.currentFileURL, newer))
        }
    }

    func testFlushUpdatesLogMDAndFinishClosesFile() throws {
        try withTempDir { root in
            let clock = MutableClock(date(16, 30, 0))
            let service = makeService(clock: clock)
            service.beginSession(makeSession(createdAt: date(16, 0, 0)), logPath: root.path)
            service.append(ChatMessage(kind: .user(text: "内容"), timestamp: clock.now),
                           title: "新会话", boundMachines: [])
            let fileURL = try XCTUnwrap(service.currentFileURL)
            let dir = fileURL.deletingLastPathComponent()

            clock.now = date(16, 40, 0)
            service.flush()
            let logMD = try String(contentsOf: dir.appendingPathComponent("log.md"),
                                   encoding: .utf8)
            XCTAssertTrue(logMD.contains("- 最后一次修改时间：2026-12-15 16:40:00"), logMD)

            let textBefore = try String(contentsOf: fileURL, encoding: .utf8)
            service.finishSession()
            XCTAssertFalse(service.isActive)
            XCTAssertNil(service.currentFileURL)
            XCTAssertEqual(service.currentFileSize, 0)
            XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), textBefore)
        }
    }

    func testUnwritablePathReportsErrorWithoutCrashing() throws {
        try withTempDir { root in
            let file = root.appendingPathComponent("not-a-directory")
            try Data("x".utf8).write(to: file)
            let clock = MutableClock(date(16, 30, 0))
            let service = makeService(clock: clock)
            var errors: [String] = []
            service.errorHandler = { errors.append($0) }
            service.beginSession(makeSession(createdAt: date(16, 0, 0)),
                                 logPath: file.path)
            XCTAssertFalse(service.isActive)
            XCTAssertFalse(errors.isEmpty)
        }
    }
}
