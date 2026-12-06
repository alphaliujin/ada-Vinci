// ClaudeBinaryLocatorTests.swift
// ClaudeBinaryLocator 的契约测试（设计文档 §6.4 的 claude 可执行文件发现顺序）。
//
// 覆盖：
// - 设置中的显式路径可执行时优先于候选链；
// - 显式路径不存在时回退到注入的候选链；
// - 候选链中不可执行的文件被拒绝，继续寻找下一个；
// - version(at:) 通过 ProcessRunner 运行 `--version`，解析首个空白分隔 token。
//
// 全部测试使用 NSTemporaryDirectory() 下的临时目录与假脚本（0700 权限），
// 用例结束即清理，绝不触碰真实的 claude 安装。

import Foundation
import XCTest
@testable import AdaControllerCore

final class ClaudeBinaryLocatorTests: XCTestCase {

    /// 每个用例独立的临时目录；结束时删除。
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = try makeTempDir()
        // 0700：仅当前用户可进入，避免临时脚本被其他用户读取。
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

    /// 在临时目录写入一个可执行的 /bin/sh 脚本并返回其 URL。
    private func makeExecutableScript(named name: String, body: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: url.path)
        return url
    }

    /// 在临时目录写入一个不可执行（0644）的文件并返回其 URL。
    private func makeNonExecutableFile(named name: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try "not a binary\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644],
                                              ofItemAtPath: url.path)
        return url
    }

    // MARK: - locate

    /// 显式路径存在且可执行时直接返回，无需查看候选链。
    func testExplicitPathWinsWhenExecutable() async throws {
        let explicit = try makeExecutableScript(named: "explicit-claude", body: "exit 0")
        let candidate = try makeExecutableScript(named: "candidate-claude", body: "exit 0")
        let locator = ClaudeBinaryLocator(candidates: [candidate], versionProbe: { _ in nil })

        let found = await locator.locate(explicitPath: explicit.path)

        XCTAssertEqual(found?.path, explicit.path, "显式路径可执行时应优先返回")
    }

    /// 显式路径不存在/不可执行时，回退到注入的候选链，跳过不存在的项。
    func testMissingExplicitPathFallsThroughToCandidates() async throws {
        let candidate = try makeExecutableScript(named: "candidate-claude", body: "exit 0")
        let missingExplicit = tempDir.appendingPathComponent("missing-explicit").path
        let missingCandidate = tempDir.appendingPathComponent("missing-candidate")
        let locator = ClaudeBinaryLocator(candidates: [missingCandidate, candidate],
                                          versionProbe: { _ in nil })

        let found = await locator.locate(explicitPath: missingExplicit)

        XCTAssertEqual(found?.path, candidate.path, "应回退到候选链中的下一个可执行文件")
    }

    /// 候选链中不可执行的文件必须被拒绝；全部不可执行时返回 nil。
    func testNonExecutableCandidateRejected() async throws {
        let nonExecutable = try makeNonExecutableFile(named: "non-exec-claude")
        let executable = try makeExecutableScript(named: "exec-claude", body: "exit 0")

        let locator = ClaudeBinaryLocator(candidates: [nonExecutable, executable],
                                          versionProbe: { _ in nil })
        let found = await locator.locate(explicitPath: nil)
        XCTAssertEqual(found?.path, executable.path, "不可执行文件应被跳过")

        let onlyNonExecutable = ClaudeBinaryLocator(candidates: [nonExecutable],
                                                    versionProbe: { _ in nil })
        let none = await onlyNonExecutable.locate(explicitPath: nil)
        XCTAssertNil(none, "候选全部不可执行时应返回 nil")
    }

    /// version(at:) 运行假二进制的 --version，取 trim 后首个空白分隔 token。
    func testVersionParsedFromFakeBinary() async throws {
        let fake = try makeExecutableScript(named: "fake-claude",
                                            body: "echo '2.1.296 (Claude Code)'")
        let locator = ClaudeBinaryLocator(candidates: [fake])

        let version = try await withTimeout(.seconds(3)) {
            await locator.version(at: fake)
        }

        XCTAssertEqual(version, "2.1.296", "应取 --version 输出的首个 token")
    }

    /// version(at:) 在 CLI 退出非零时返回 nil（失败静默，不抛错）。
    func testVersionReturnsNilOnFailure() async throws {
        let fake = try makeExecutableScript(named: "failing-claude",
                                            body: "echo 'boom' >&2\nexit 1")
        let locator = ClaudeBinaryLocator(candidates: [fake])

        let version = try await withTimeout(.seconds(3)) {
            await locator.version(at: fake)
        }

        XCTAssertNil(version, "非零退出应返回 nil")
    }
}
