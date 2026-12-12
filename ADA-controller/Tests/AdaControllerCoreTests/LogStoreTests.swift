// LogStoreTests.swift
// 日志环形缓冲（LogStore）的契约测试。
//
// 覆盖：
// - append 后 snapshot 按最旧→最新返回，级别/来源/文本可读；
// - 文本在入缓冲前经 SecretMasker 掩码，snapshot 与 exportData 都不含原始密钥；
// - 环形上限淘汰最旧条目，capacity ≤ 0 按 1 处理；
// - exportData 的精确行格式（ISO8601 时间 + [级别] + 来源 + 文本）与末尾换行；
// - 设置 fileURL 时逐条追加掩码后的 NDJSON 行，目录 0700、文件 0600；
// - 文件写入失败必须被静默吞掉，内存缓冲仍正常工作；
// - maskSecrets(in:) 与 SecretMasker.mask 行为一致。

import Foundation
import XCTest
@testable import AdaControllerCore

final class LogStoreTests: XCTestCase {

    // MARK: - 测试支撑

    /// 读取文件/目录的 POSIX 权限位（例如 0o600）。
    private func posixPermissions(of url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
    }

    // MARK: - 基础追加与掩码

    func testAppendStoresEntriesOldestToNewest() async throws {
        let store = LogStore(capacity: 10)
        await store.append(level: .debug, source: "app", text: "启动")
        await store.append(level: .info, source: "relay", text: "已连接")
        await store.append(level: .error, source: "claude", text: "进程退出")

        let snapshot = await store.snapshot()
        XCTAssertEqual(snapshot.map(\.level), [.debug, .info, .error])
        XCTAssertEqual(snapshot.map(\.source), ["app", "relay", "claude"])
        XCTAssertEqual(snapshot.map(\.text), ["启动", "已连接", "进程退出"])
        // id 唯一：Identifiable 列表按 id 增量更新。
        XCTAssertEqual(Set(snapshot.map(\.id)).count, 3)
    }

    func testAppendMasksSecretsInSnapshotAndExport() async throws {
        let store = LogStore(capacity: 10)
        // 40 位长串命中 SecretMasker 的「32 位及以上疑似密钥」规则。
        let secret = String(repeating: "s", count: 40)
        await store.append(level: .info, source: "relay",
                           text: "token=\(secret) 已连接")

        let snapshot = await store.snapshot()
        let entry = try XCTUnwrap(snapshot.first)
        XCTAssertTrue(entry.text.contains(SecretMasker.placeholder),
                      "入缓冲前必须掩码为占位符：\(entry.text)")
        XCTAssertFalse(entry.text.contains(secret),
                       "原始密钥绝不能出现在内存缓冲中")
        XCTAssertTrue(entry.text.contains("已连接"), "非密钥文本应保留")

        // 导出数据同样只能看到掩码后的文本。
        let exportData = await store.exportData()
        let exportText = try XCTUnwrap(String(data: exportData, encoding: .utf8))
        XCTAssertTrue(exportText.contains(SecretMasker.placeholder))
        XCTAssertFalse(exportText.contains(secret),
                       "原始密钥绝不能出现在导出数据中")
    }

    func testMaskSecretsDelegatesToSecretMasker() async {
        let store = LogStore()
        let token = String(repeating: "q", count: 33)
        let input = "Authorization: Bearer \(token)"
        let masked = await store.maskSecrets(in: input)
        XCTAssertEqual(masked, SecretMasker.mask(input))
        XCTAssertFalse(masked.contains(token))
    }

    // MARK: - 环形容量

    func testRingCapacityEvictsOldestEntries() async {
        let store = LogStore(capacity: 3)
        for index in 1...5 {
            await store.append(level: .debug, source: "test", text: "\(index)")
        }
        let texts = await store.snapshot().map(\.text)
        XCTAssertEqual(texts, ["3", "4", "5"],
                       "超过上限时应淘汰最旧条目、保留最新 capacity 条")
    }

    func testNonPositiveCapacityTreatedAsOne() async {
        let store = LogStore(capacity: 0)
        await store.append(level: .debug, source: "test", text: "a")
        await store.append(level: .debug, source: "test", text: "b")
        let texts = await store.snapshot().map(\.text)
        XCTAssertEqual(texts, ["b"], "capacity ≤ 0 应按 1 处理，只保留最新一条")
    }

    // MARK: - 导出格式

    func testExportDataFormatAndTrailingNewline() async throws {
        let store = LogStore(capacity: 10)
        await store.append(level: .warn, source: "claude", text: "第一行")
        await store.append(level: .error, source: "relay", text: "第二行")

        let exportData = await store.exportData()
        let exportText = try XCTUnwrap(String(data: exportData, encoding: .utf8))
        XCTAssertTrue(exportText.hasSuffix("\n"), "非空导出应以换行结尾")

        let lines = exportText.split(separator: "\n", omittingEmptySubsequences: false)
        // 末尾换行后 split 会额外产生一个空串。
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines.last, "")

        // 精确行格式："<ISO8601> [<level>] <source>: <text>"。
        let first = String(lines[0])
        XCTAssertNotNil(first.range(
            of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z \[warn\] claude: 第一行$"#,
            options: .regularExpression), "导出行格式不符：\(first)")
        let second = String(lines[1])
        XCTAssertNotNil(second.range(
            of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z \[error\] relay: 第二行$"#,
            options: .regularExpression), "导出行格式不符：\(second)")

        // 时间戳应接近当前时间（ISO8601DateFormatter 默认 GMT、秒级精度）。
        let timestampPart = String(first.prefix(20))
        let timestamp = try XCTUnwrap(ISO8601DateFormatter().date(from: timestampPart),
                                      "导出行应以可解析的 ISO8601 时间开头：\(first)")
        XCTAssertLessThan(abs(timestamp.timeIntervalSinceNow), 60,
                          "日志时间戳应接近当前时间")
    }

    func testExportDataEmptyWhenNoEntries() async {
        let store = LogStore()
        let data = await store.exportData()
        XCTAssertEqual(data, Data(), "无日志时导出应为空 Data")
    }

    // MARK: - 文件日志

    func testFileLogAppendsMaskedNDJSONLinesWithPermissions() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let logURL = root.appendingPathComponent("logs/ada-controller.log")
        let store = LogStore(capacity: 10, fileURL: logURL)

        let secret = String(repeating: "k", count: 48)
        await store.append(level: .info, source: "relay", text: "第一条")
        await store.append(level: .error, source: "claude", text: "token \(secret)")

        // 父目录 0700、日志文件 0600。
        XCTAssertEqual(try posixPermissions(of: logURL.deletingLastPathComponent()) & 0o777,
                       0o700, "日志父目录权限应为 0700")
        XCTAssertEqual(try posixPermissions(of: logURL) & 0o777, 0o600,
                       "日志文件权限应为 0600")

        // 原始文件内容绝不能包含密钥。
        let content = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertFalse(content.contains(secret), "日志文件绝不能包含原始密钥")

        // 每条日志一行 NDJSON，可按 LogEntry 逐行解码。
        let lines = content.split(separator: "\n")
        XCTAssertEqual(lines.count, 2, "每次 append 应追加一行 NDJSON")

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let first = try decoder.decode(LogEntry.self, from: Data(lines[0].utf8))
        XCTAssertEqual(first.level, .info)
        XCTAssertEqual(first.source, "relay")
        XCTAssertEqual(first.text, "第一条")
        let second = try decoder.decode(LogEntry.self, from: Data(lines[1].utf8))
        XCTAssertEqual(second.level, .error)
        XCTAssertEqual(second.source, "claude")
        XCTAssertTrue(second.text.contains(SecretMasker.placeholder))
    }

    func testFileLogRotatesWhenReachingSizeLimit() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let logURL = root.appendingPathComponent("logs.ndjson")
        let store = LogStore(capacity: 100, fileURL: logURL, maxFileBytes: 600)

        for index in 1...12 {
            await store.append(level: .debug, source: "test",
                               text: "第\(index)条：" + String(repeating: "x", count: 80))
        }

        let backup = logURL.appendingPathExtension("1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path),
                      "超过上限后应生成 .1 备份")
        let attributes = try FileManager.default.attributesOfItem(atPath: logURL.path)
        let currentSize = try XCTUnwrap(attributes[.size] as? NSNumber).intValue
        XCTAssertLessThan(currentSize, 600 + 1024, "当前日志应保持在上限附近")

        // 轮转后的新文件仍是合法 NDJSON，最后一条最新日志在末尾。
        let content = try String(contentsOf: logURL, encoding: .utf8)
        let lastLine = try XCTUnwrap(content.split(separator: "\n").last)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let entry = try decoder.decode(LogEntry.self, from: Data(lastLine.utf8))
        XCTAssertEqual(entry.level, .debug)
        XCTAssertTrue(entry.text.hasPrefix("第12条"))
    }

    func testFileErrorsAreSwallowedAndMemoryBufferStillWorks() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        // 用普通文件占住父目录路径，使日志目录无法创建，写入必然失败。
        let blocker = root.appendingPathComponent("blocked")
        try Data("x".utf8).write(to: blocker)

        let store = LogStore(capacity: 5,
                             fileURL: blocker.appendingPathComponent("ada.log"))
        // append 不抛错、不崩溃，且条目仍进入内存环形缓冲。
        await store.append(level: .error, source: "test", text: "文件不可写")

        let snapshot = await store.snapshot()
        XCTAssertEqual(snapshot.map(\.text), ["文件不可写"])
    }

    // MARK: - 级别原始值

    func testLogLevelRawValues() {
        XCTAssertEqual(LogLevel.allCases.map(\.rawValue),
                       ["debug", "info", "warn", "error"],
                       "日志级别原始值已固定，供日志文件与导出格式使用")
    }
}
