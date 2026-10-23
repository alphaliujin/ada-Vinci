import XCTest
import Darwin
@testable import AdaAgent
import TestSupport

final class FileToolsTests: XCTestCase {
    /// 直接调用工具闭包：文件工具不写通知，通道仅用于构造 ToolContext。
    private func call(_ tool: String, _ args: [String: Any]) async throws -> [String: Any] {
        var registry = ToolRegistry()
        registerFileTools(&registry)
        guard let t = registry.tool(named: tool) else { throw RPCError(code: -32602, message: "no tool") }
        let (client, ch) = try await makeMCPChannel(registry: ToolRegistry())
        addTeardownBlock { await client.close() }
        let context = ToolContext(channel: ch, notifications: NDJSONWriter(channel: ch))
        return try await t.run(try JSONSerialization.data(withJSONObject: args), context)
    }

    private func tempPath(_ ext: String) -> String {
        NSTemporaryDirectory() + "ada-\(UUID().uuidString).\(ext)"
    }

    private func tempDir() throws -> String {
        let dir = NSTemporaryDirectory() + "ada-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    func testWriteReadRoundtrip() async throws {
        let path = tempPath("bin")
        let payload = Data("hello ada".utf8)
        let w = try await call("file_write", ["path": path, "data": payload.base64EncodedString()])
        XCTAssertEqual(w["written"] as? Int, payload.count)
        let r = try await call("file_read", ["path": path])
        XCTAssertEqual(r["data"] as? String, payload.base64EncodedString())
        XCTAssertEqual(r["totalSize"] as? Int, payload.count)
        XCTAssertEqual(r["eof"] as? Bool, true)
        try? FileManager.default.removeItem(atPath: path)
    }

    func testReadPagination() async throws {
        let path = tempPath("bin")
        try Data("0123456789".utf8).write(to: URL(fileURLWithPath: path))
        let r = try await call("file_read", ["path": path, "offset": 3, "limit": 4])
        XCTAssertEqual(Data(base64Encoded: r["data"] as! String), Data("3456".utf8))
        XCTAssertEqual(r["eof"] as? Bool, false)
        try? FileManager.default.removeItem(atPath: path)
    }

    /// Go 回归语义：文件大小恰为 limit 整数倍时最后一页 eof=false；
    /// offset 位于或越过 EOF 时返回空数据且 eof=true，而非错误。
    func testReadEOFAtBoundary() async throws {
        let path = tempPath("bin")
        try Data("abcd".utf8).write(to: URL(fileURLWithPath: path))
        let full = try await call("file_read", ["path": path, "limit": 4])
        XCTAssertEqual(Data(base64Encoded: full["data"] as! String), Data("abcd".utf8))
        XCTAssertEqual(full["eof"] as? Bool, false)

        let atEnd = try await call("file_read", ["path": path, "offset": 4])
        XCTAssertEqual(atEnd["data"] as? String, "")
        XCTAssertEqual(atEnd["totalSize"] as? Int, 4)
        XCTAssertEqual(atEnd["eof"] as? Bool, true)

        let pastEnd = try await call("file_read", ["path": path, "offset": 99])
        XCTAssertEqual(pastEnd["data"] as? String, "")
        XCTAssertEqual(pastEnd["eof"] as? Bool, true)
        try? FileManager.default.removeItem(atPath: path)
    }

    func testReadMissingFileReturnsNotFound() async throws {
        do {
            _ = try await call("file_read", ["path": "/definitely/not/exist-\(UUID().uuidString)"])
            XCTFail("应 -32003")
        } catch let e as RPCError { XCTAssertEqual(e.code, -32003) }
    }

    func testEditUniqueAndNonUnique() async throws {
        let path = tempPath("txt")
        try Data("foo bar foo".utf8).write(to: URL(fileURLWithPath: path))
        let r = try await call("file_edit", ["path": path, "oldText": "bar", "newText": "baz"])
        XCTAssertEqual(r["replaced"] as? Int, 1)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "foo baz foo")
        do {
            _ = try await call("file_edit", ["path": path, "oldText": "foo", "newText": "x"])
            XCTFail("应 -32002")
        } catch let e as RPCError { XCTAssertEqual(e.code, -32002) }
        try? FileManager.default.removeItem(atPath: path)
    }

    /// spec §4.2：仅唯一匹配允许；零匹配同样归 -32002，且不得改动文件。
    func testEditZeroMatches() async throws {
        let path = tempPath("txt")
        try Data("foo bar".utf8).write(to: URL(fileURLWithPath: path))
        do {
            _ = try await call("file_edit", ["path": path, "oldText": "zzz", "newText": "x"])
            XCTFail("应 -32002")
        } catch let e as RPCError { XCTAssertEqual(e.code, -32002) }
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "foo bar")
        try? FileManager.default.removeItem(atPath: path)
    }

    /// 超大文件必须在读取前以 -32602 拒绝（稀疏文件避免真实占用 32 MiB）。
    func testEditRejectsOversizedFile() async throws {
        let path = tempPath("bin")
        XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: nil))
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.truncate(atOffset: UInt64(32 << 20) + 1)
        try handle.close()
        do {
            _ = try await call("file_edit", ["path": path, "oldText": "x", "newText": "y"])
            XCTFail("应 -32602")
        } catch let e as RPCError { XCTAssertEqual(e.code, -32602) }
        let size = (try FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value
        XCTAssertEqual(size, Int64(32 << 20) + 1)
        try? FileManager.default.removeItem(atPath: path)
    }

    func testMissingParentRejected() async throws {
        let path = NSTemporaryDirectory() + "missing-\(UUID().uuidString)/x.bin"
        do {
            _ = try await call("file_write", ["path": path, "data": ""])
            XCTFail("应 -32602")
        } catch let e as RPCError { XCTAssertEqual(e.code, -32602) }
    }

    /// 缺 data 键与合法空 base64 必须区分：前者 -32602，后者截断为 0 字节。
    func testWriteEmptyDataAndMissingData() async throws {
        let path = tempPath("bin")
        try Data("stale".utf8).write(to: URL(fileURLWithPath: path))
        let w = try await call("file_write", ["path": path, "data": ""])
        XCTAssertEqual(w["written"] as? Int, 0)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)).count, 0)
        do {
            _ = try await call("file_write", ["path": path])
            XCTFail("缺 data 应 -32602")
        } catch let e as RPCError { XCTAssertEqual(e.code, -32602) }
        try? FileManager.default.removeItem(atPath: path)
    }

    /// Go os.WriteFile 语义：mode 仅在创建时生效且受 umask 掩码；覆盖已存在文件绝不改权限。
    func testWriteAppliesMode() async throws {
        let path = tempPath("bin")
        _ = try await call("file_write", ["path": path, "data": "", "mode": 0o600])
        let firstPerms = (try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
        XCTAssertEqual(firstPerms & ~0o600, 0, "新文件权限不得含请求 mode 之外的位（umask 可清除位）")

        // 显式 mode 覆盖已存在文件：权限保持不变（chmod 已移除，对齐 Go）。
        _ = try await call("file_write", ["path": path, "data": "", "mode": 0o644])
        let afterRewrite = (try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
        XCTAssertEqual(afterRewrite, firstPerms, "覆盖已存在文件时显式 mode 不得改变原权限")

        let defaultPath = tempPath("bin")
        _ = try await call("file_write", ["path": defaultPath, "data": ""])
        let defaultPerms = (try FileManager.default.attributesOfItem(atPath: defaultPath)[.posixPermissions] as? NSNumber)?.intValue ?? -1
        XCTAssertEqual(defaultPerms & ~0o644, 0, "缺省 0644 之外不得有位（umask 可清除位）")

        // 覆盖已存在文件且未显式给 mode 时保留原权限（默认 0644 不得放宽）。
        let preserved = tempPath("bin")
        try Data("x".utf8).write(to: URL(fileURLWithPath: preserved))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: preserved)
        _ = try await call("file_write", ["path": preserved, "data": Data("y".utf8).base64EncodedString()])
        let preservedPerms = (try FileManager.default.attributesOfItem(atPath: preserved)[.posixPermissions] as? NSNumber)?.intValue ?? -1
        XCTAssertEqual(preservedPerms, 0o600)
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: defaultPath)
        try? FileManager.default.removeItem(atPath: preserved)
    }

    /// FIFO/设备等非普通文件在 open 前即拒绝，避免阻塞串行 worker。
    func testNonRegularTargetRejected() async throws {
        let dir = try tempDir()
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        let fifo = dir + "/pipe"
        guard mkfifo(fifo, 0o600) == 0 else {
            throw XCTSkip("mkfifo 不可用")
        }
        for tool in ["file_read", "file_write", "file_edit"] {
            do {
                _ = try await call(tool, ["path": fifo, "data": "", "oldText": "x", "newText": "y"])
                XCTFail("\(tool) 对 FIFO 应 -32602")
            } catch let e as RPCError { XCTAssertEqual(e.code, -32602) }
        }
    }

    func testListStatDelete() async throws {
        let dir = try tempDir()
        try Data("1".utf8).write(to: URL(fileURLWithPath: dir + "/a.txt"))
        try Data("12".utf8).write(to: URL(fileURLWithPath: dir + "/b.txt"))
        let list = try await call("file_list", ["path": dir])
        let entries = list["entries"] as! [[String: Any]]
        XCTAssertEqual(entries.map { $0["name"] as! String }, ["a.txt", "b.txt"])
        XCTAssertEqual(entries[0]["size"] as? Int, 1)
        XCTAssertEqual(entries[1]["size"] as? Int, 2)
        XCTAssertEqual(entries[0]["isDir"] as? Bool, false)
        XCTAssertNotNil(ISO8601DateFormatter().date(from: entries[0]["modTime"] as? String ?? ""))
        let stat = try await call("file_stat", ["path": dir + "/a.txt"])
        XCTAssertEqual(stat["size"] as? Int, 1)
        XCTAssertEqual(stat["isDir"] as? Bool, false)
        XCTAssertFalse((stat["mode"] as? String ?? "").isEmpty)
        _ = try await call("file_delete", ["path": dir + "/a.txt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/a.txt"))
        try? FileManager.default.removeItem(atPath: dir)
    }

    /// 批量条目复用单个 ISO8601DateFormatter：3 个条目的 modTime 都必须是
    /// RFC3339（UTC，秒级，以 Z 结尾）且与实际 mtime 一致。
    func testFileListBatchModTime() async throws {
        let dir = try tempDir()
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        for name in ["a.txt", "b.txt", "c.txt"] {
            try Data(name.utf8).write(to: URL(fileURLWithPath: dir + "/" + name))
        }
        let list = try await call("file_list", ["path": dir])
        let entries = list["entries"] as! [[String: Any]]
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(Set(entries.map { $0["name"] as! String }), ["a.txt", "b.txt", "c.txt"])

        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime]
        parser.timeZone = TimeZone(identifier: "UTC")
        let pattern = #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$"#
        for entry in entries {
            guard let name = entry["name"] as? String,
                  let modTime = entry["modTime"] as? String else {
                XCTFail("条目缺 name/modTime")
                continue
            }
            XCTAssertNotNil(modTime.range(of: pattern, options: .regularExpression),
                            "modTime 非 RFC3339（UTC）格式: \(modTime)")
            guard let date = parser.date(from: modTime) else {
                XCTFail("modTime 无法按 ISO8601 解析: \(modTime)")
                continue
            }
            // 与文件实际 mtime 的整秒部分一致（格式化丢失亚秒精度）。
            let attrs = try FileManager.default.attributesOfItem(atPath: dir + "/" + name)
            let expected = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            XCTAssertEqual(date.timeIntervalSince1970, expected.rounded(.down), accuracy: 1.0)
        }
    }

    func testDeleteEmptyDirectorySucceeds() async throws {
        let dir = try tempDir()
        let empty = dir + "/empty"
        try FileManager.default.createDirectory(atPath: empty, withIntermediateDirectories: false)
        let r = try await call("file_delete", ["path": empty])
        XCTAssertEqual(r["deleted"] as? Bool, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: empty))
        try? FileManager.default.removeItem(atPath: dir)
    }

    func testDeleteNonEmptyDirectoryRejected() async throws {
        let dir = try tempDir()
        let inner = dir + "/x.txt"
        try Data("x".utf8).write(to: URL(fileURLWithPath: inner))
        do {
            _ = try await call("file_delete", ["path": dir])
            XCTFail("非空目录应 -32602")
        } catch let e as RPCError { XCTAssertEqual(e.code, -32602) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir))
        XCTAssertTrue(FileManager.default.fileExists(atPath: inner))
        try? FileManager.default.removeItem(atPath: dir)
    }

    /// 符号链接按链接本身删除：指向非空目录的链接与悬空链接都可删除，目标不受影响。
    func testDeleteSymlinkRemovesLinkOnly() async throws {
        let dir = try tempDir()
        let target = dir + "/target.txt"
        try Data("keep".utf8).write(to: URL(fileURLWithPath: target))
        let link = dir + "/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        _ = try await call("file_delete", ["path": link])
        XCTAssertFalse(FileManager.default.fileExists(atPath: link))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target))

        let dangling = dir + "/dangling"
        try FileManager.default.createSymbolicLink(
            atPath: dangling, withDestinationPath: dir + "/nope")
        _ = try await call("file_delete", ["path": dangling])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dangling))
        try? FileManager.default.removeItem(atPath: dir)
    }
}
