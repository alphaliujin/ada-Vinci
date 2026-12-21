// HermesBinaryLocatorTests.swift
// HermesBinaryLocator 的契约测试：hermes-acp 可执行文件发现与版本解析。

import Foundation
import XCTest
@testable import AdaControllerCore

final class HermesBinaryLocatorTests: XCTestCase {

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

    private func makeExecutableScript(named name: String, body: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: url.path)
        return url
    }

    private func makeNonExecutableFile(named name: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try "not a binary\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644],
                                              ofItemAtPath: url.path)
        return url
    }

    func testExplicitPathWins() async throws {
        let explicit = try makeExecutableScript(named: "explicit-hermes", body: "exit 0")
        let candidate = try makeExecutableScript(named: "candidate-hermes", body: "exit 0")
        let locator = HermesBinaryLocator(candidates: [candidate], versionProbe: { _ in nil })

        let found = await locator.locate(explicitPath: explicit.path)

        XCTAssertEqual(found?.path, explicit.path)
    }

    func testFallsBackToCandidateChain() async throws {
        let candidate = try makeExecutableScript(named: "candidate-hermes", body: "exit 0")
        let missing = tempDir.appendingPathComponent("missing-candidate")
        let locator = HermesBinaryLocator(candidates: [missing, candidate],
                                          versionProbe: { _ in nil })

        let found = await locator.locate(explicitPath: tempDir.appendingPathComponent("nope").path)

        XCTAssertEqual(found?.path, candidate.path)
    }

    func testIgnoresNonExecutableCandidates() async throws {
        let nonExecutable = try makeNonExecutableFile(named: "non-exec-hermes")
        let executable = try makeExecutableScript(named: "exec-hermes", body: "exit 0")

        let locator = HermesBinaryLocator(candidates: [nonExecutable, executable],
                                          versionProbe: { _ in nil })
        let found = await locator.locate(explicitPath: nil)
        XCTAssertEqual(found?.path, executable.path)

        let onlyNonExecutable = HermesBinaryLocator(candidates: [nonExecutable],
                                                    versionProbe: { _ in nil })
        let none = await onlyNonExecutable.locate(explicitPath: nil)
        XCTAssertNil(none)
    }

    func testVersionParsesFirstToken() async throws {
        let fake = try makeExecutableScript(named: "fake-hermes",
                                            body: "echo '1.0.8+abc (Hermes Agent)'")
        let locator = HermesBinaryLocator(candidates: [fake])

        let version = try await withTimeout(.seconds(3)) {
            await locator.version(at: fake)
        }

        XCTAssertEqual(version, "1.0.8+abc")
    }

    func testVersionReturnsNilOnFailure() async throws {
        let fake = try makeExecutableScript(named: "failing-hermes",
                                            body: "echo 'boom' >&2\nexit 1")
        let locator = HermesBinaryLocator(candidates: [fake])

        let version = try await withTimeout(.seconds(3)) {
            await locator.version(at: fake)
        }

        XCTAssertNil(version)
    }
}
