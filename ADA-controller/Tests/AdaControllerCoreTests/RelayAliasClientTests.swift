// RelayAliasClientTests.swift
// 控制端别名同步客户端：URL 推导、鉴权/JSON 请求与错误处理。

import XCTest
@testable import AdaControllerCore

private final class AliasRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    var statusCode = 200
    var responseRequest: URLRequest? { lock.lock(); defer { lock.unlock() }; return _requests.last }
    var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return _requests }
    func record(_ request: URLRequest) {
        lock.lock()
        _requests.append(request)
        lock.unlock()
    }
    func fetch(_ request: URLRequest) async throws -> (Data, URLResponse) {
        record(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: statusCode,
                                       httpVersion: nil, headerFields: nil)!
        return (Data(), response)
    }
}

final class RelayAliasClientTests: XCTestCase {
    private static let key = "WIN-LA874NJ8C95（10.67.58.241）"

    func testEndpointURLConvertsSchemePreservesBasePathAndEncodesKey() throws {
        let url = try RelayAliasClient.endpointURL(
            relayURL: URL(string: "wss://relay.example/base/")!, machineKey: Self.key)
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "relay.example")
        XCTAssertEqual(
            url.absoluteString,
            "https://relay.example/base/api/discovery/machines/"
                + "WIN-LA874NJ8C95%EF%BC%8810.67.58.241%EF%BC%89/alias")

        let ws = try RelayAliasClient.endpointURL(
            relayURL: URL(string: "ws://127.0.0.1:8080")!, machineKey: "plain")
        XCTAssertEqual(ws.absoluteString,
                       "http://127.0.0.1:8080/api/discovery/machines/plain/alias")
    }

    func testSetAliasSendsPutWithBearerAndJSONBody() async throws {
        let box = AliasRequestBox()
        let client = RelayAliasClient(fetch: { try await box.fetch($0) })
        try await client.setAlias(relayURL: URL(string: "wss://relay.example")!,
                                  token: "C-token", machineKey: "box",
                                  alias: "办公室主机")
        let request = try XCTUnwrap(box.responseRequest)
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.url?.path, "/api/discovery/machines/box/alias")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer C-token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let body = try JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody))
            as? [String: String]
        XCTAssertEqual(body?["alias"], "办公室主机")
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Ada-Machine-Token-Hashes"))

        let hash = String(repeating: "a", count: 64)
        try await client.setAlias(relayURL: URL(string: "wss://relay.example")!,
                                  token: "C-token", machineKey: "box",
                                  alias: "办公室主机", machineTokenHashes: [hash])
        let scoped = try XCTUnwrap(box.responseRequest)
        XCTAssertEqual(scoped.value(forHTTPHeaderField: "X-Ada-Machine-Token-Hashes"), hash)

        try await client.setAlias(relayURL: URL(string: "wss://relay.example")!,
                                  token: "C-token", machineKey: "box", alias: nil)
        let clear = try XCTUnwrap(box.responseRequest)
        let clearBody = try JSONSerialization.jsonObject(with: try XCTUnwrap(clear.httpBody))
            as? [String: String]
        XCTAssertEqual(clearBody?["alias"], "", "清除别名发送空字符串")
    }

    func testNonSuccessStatusThrowsHTTPError() async {
        let box = AliasRequestBox()
        box.statusCode = 401
        let client = RelayAliasClient(fetch: { try await box.fetch($0) })
        do {
            try await client.setAlias(relayURL: URL(string: "wss://relay.example")!,
                                      token: "bad", machineKey: "box", alias: "x")
            XCTFail("401 应抛错")
        } catch let error as RelayAliasClient.ClientError {
            XCTAssertEqual(error, .httpStatus(401))
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
    }
}
