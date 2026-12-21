// HermesACPClientTests.swift
// HermesACPClient 的 JSON-RPC 2.0 NDJSON 编解码与请求关联测试。

import Foundation
import XCTest
@testable import AdaControllerCore

final class HermesACPClientTests: XCTestCase {

    /// 记录写出的 NDJSON 行。
    private actor Capture {
        var lines: [String] = []
        func append(_ data: Data) {
            lines.append(String(decoding: data, as: UTF8.self))
        }
        func objects() -> [[String: Any]] {
            lines.compactMap { JSONLineCodec.object(from: Data($0.utf8)) }
        }
    }

    private func makeClient(capture: Capture,
                            timeout: TimeInterval = 0.5) -> HermesACPClient {
        HermesACPClient(write: { data in await capture.append(data) },
                        defaultTimeout: timeout)
    }

    func testRequestWritesNDJSONAndResolvesMatchingID() async throws {
        let capture = Capture()
        let client = makeClient(capture: capture)
        let task = Task {
            await client.request("initialize", params: ["protocolVersion": 1])
        }
        let sent = await waitForRequests(capture, count: 1)
        let first = try XCTUnwrap(sent.first)
        XCTAssertEqual(first["jsonrpc"] as? String, "2.0")
        XCTAssertEqual(first["id"] as? Int, 1)
        XCTAssertEqual(first["method"] as? String, "initialize")
        let rawLine = await capture.lines.first ?? ""
        XCTAssertTrue(rawLine.hasSuffix("\n"))
        await client.handleLine(Data(#"{"jsonrpc":"2.0","id":1,"result":{"ok":true}}"#.utf8))
        let result = await task.value
        let value = try result.get()
        XCTAssertEqual(value["ok"] as? Bool, true)
    }

    func testConcurrentRequestsMatchByIDOutOfOrder() async throws {
        let capture = Capture()
        let client = makeClient(capture: capture)
        let first = Task { await client.request("a", params: [:]) }
        let second = Task { await client.request("b", params: [:]) }
        let sent = await waitForRequests(capture, count: 2)
        let idA = try XCTUnwrap(sent.first { ($0["method"] as? String) == "a" }?["id"] as? Int)
        let idB = try XCTUnwrap(sent.first { ($0["method"] as? String) == "b" }?["id"] as? Int)
        XCTAssertNotEqual(idA, idB)
        await client.handleLine(Data(#"{"jsonrpc":"2.0","id":\#(idB),"result":{"v":"b"}}"#.utf8))
        await client.handleLine(Data(#"{"jsonrpc":"2.0","id":\#(idA),"result":{"v":"a"}}"#.utf8))
        let a = try await first.value.get()
        let b = try await second.value.get()
        XCTAssertEqual(a["v"] as? String, "a")
        XCTAssertEqual(b["v"] as? String, "b")
    }

    func testRPCErrorMapsToFailure() async throws {
        let capture = Capture()
        let client = makeClient(capture: capture)
        let task = Task { await client.request("x", params: [:]) }
        _ = await waitForRequests(capture, count: 1)
        await client.handleLine(Data(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"Method not found"}}"#.utf8))
        let result = await task.value
        if case .failure(let error) = result {
            XCTAssertEqual(error, .rpc(code: -32601, message: "Method not found"))
        } else {
            XCTFail("expected rpc failure")
        }
    }

    func testNotificationInvokesHandler() async throws {
        let capture = Capture()
        let client = makeClient(capture: capture)
        let seen = SeenBox()
        await client.setHandlers(
            notification: { method, params in seen.append(method + ":" + ((params["x"] as? String) ?? "")) },
            request: { _, _, _ in nil })
        await client.handleLine(Data(#"{"jsonrpc":"2.0","method":"session/update","params":{"x":"hi"}}"#.utf8))
        XCTAssertEqual(seen.values, ["session/update:hi"])
    }

    func testUnknownRequestGetsMethodNotFound() async throws {
        let capture = Capture()
        let client = makeClient(capture: capture)
        await client.setHandlers(notification: { _, _ in }, request: { _, _, _ in nil })
        await client.handleLine(Data(#"{"jsonrpc":"2.0","id":7,"method":"unknown/thing","params":{}}"#.utf8))
        let sent = await waitForRequests(capture, count: 1)
        let response = try XCTUnwrap(sent.first)
        XCTAssertEqual(response["id"] as? Int, 7)
        let error = try XCTUnwrap(response["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, -32601)
    }

    func testHandlerReplyIsWrittenAsResponse() async throws {
        let capture = Capture()
        let client = makeClient(capture: capture)
        await client.setHandlers(
            notification: { _, _ in },
            request: { id, method, _ in
                XCTAssertEqual(method, "session/request_permission")
                return .result(["outcome": ["outcome": "cancelled"]])
            })
        await client.handleLine(Data(#"{"jsonrpc":"2.0","id":9,"method":"session/request_permission","params":{}}"#.utf8))
        let sent = await waitForRequests(capture, count: 1)
        let response = try XCTUnwrap(sent.first)
        XCTAssertEqual(response["jsonrpc"] as? String, "2.0")
        XCTAssertEqual(response["id"] as? Int, 9)
        let result = try XCTUnwrap(response["result"] as? [String: Any])
        XCTAssertEqual((result["outcome"] as? [String: Any])?["outcome"] as? String, "cancelled")
    }

    func testRequestTimeoutReturnsTimeout() async {
        let capture = Capture()
        let client = makeClient(capture: capture, timeout: 0.05)
        let result = await client.request("slow", params: [:])
        if case .failure(let error) = result {
            XCTAssertEqual(error, .timeout)
        } else {
            XCTFail("expected timeout")
        }
    }

    func testInvalidLineIsIgnored() async {
        let capture = Capture()
        let client = makeClient(capture: capture)
        let seen = SeenBox()
        await client.setHandlers(notification: { m, _ in seen.append(m) }, request: { _, _, _ in nil })
        await client.handleLine(Data("not json".utf8))
        await client.handleLine(Data("[1,2,3]".utf8))
        XCTAssertEqual(seen.values, [])
    }

    func testFailAllPendingResolvesProcessExited() async {
        let capture = Capture()
        let client = makeClient(capture: capture)
        let task = Task { await client.request("x", params: [:]) }
        _ = await waitForRequests(capture, count: 1)
        await client.failAllPending(.processExited)
        let result = await task.value
        if case .failure(let error) = result {
            XCTAssertEqual(error, .processExited)
        } else {
            XCTFail("expected processExited")
        }
    }

    // MARK: - 辅助

    private func waitForRequests(_ capture: Capture, count: Int,
                                 file: StaticString = #filePath, line: UInt = #line) async -> [[String: Any]] {
        let ok = await waitUntil(timeout: .seconds(2)) {
            await capture.objects().count >= count
        }
        XCTAssertTrue(ok, "expected \(count) request(s) written", file: file, line: line)
        return await capture.objects()
    }
}

/// 线程安全字符串记录。
private final class SeenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ value: String) {
        lock.lock(); storage.append(value); lock.unlock()
    }
    var values: [String] {
        lock.lock(); defer { lock.unlock() }; return storage
    }
}
