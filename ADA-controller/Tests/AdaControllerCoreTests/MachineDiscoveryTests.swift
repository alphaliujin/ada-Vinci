import XCTest
import AdaProtocol
@testable import AdaControllerCore

/// 文件级纯函数，避免 @Sendable fetch 闭包捕获 XCTestCase（Swift 6 并发检查）。
private func makeResponse(_ status: Int, _ url: URL) -> HTTPURLResponse {
    HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
}

final class MachineDiscoveryTests: XCTestCase {
    private final class RequestBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: URLRequest?
        func set(_ r: URLRequest) { lock.lock(); value = r; lock.unlock() }
        var request: URLRequest? { lock.lock(); defer { lock.unlock() }; return value }
    }

    func testDiscoveryURLMapping() throws {
        let cases: [(String, String)] = [
            ("wss://relay.example.com", "https://relay.example.com/api/discovery/machines"),
            ("ws://127.0.0.1:8080", "http://127.0.0.1:8080/api/discovery/machines"),
            ("https://relay.example.com:8443/ada", "https://relay.example.com:8443/ada/api/discovery/machines"),
            ("wss://relay.example.com/ada/", "https://relay.example.com/ada/api/discovery/machines"),
        ]
        for (input, want) in cases {
            let url = try RelayMachineDiscovery.discoveryURL(XCTUnwrap(URL(string: input)))
            XCTAssertEqual(url.absoluteString, want, input)
        }
    }

    func testDiscoverSendsBearerAndParsesMachines() async throws {
        let box = RequestBox()
        let body = """
        {"machines":[{"key":"WIN-PC（10.0.0.2）","name":"win-group","identity":"WIN-PC（10.0.0.2）","os":"windows",
          "arch":"amd64","agentVersion":"0.1.0","connectedForSec":42,"extra":"ignored"}]}
        """.data(using: .utf8)!
        let discovery = RelayMachineDiscovery(
            relayURL: try XCTUnwrap(URL(string: "wss://relay.example.com")),
            token: "C-test",
            fetch: { request in
                box.set(request)
                return (body, makeResponse(200, request.url!))
            })
        let machines = try await discovery.discoverMachines()
        XCTAssertEqual(box.request?.httpMethod, "GET")
        XCTAssertEqual(box.request?.value(forHTTPHeaderField: "Authorization"), "Bearer C-test")
        XCTAssertEqual(box.request?.url?.absoluteString,
                       "https://relay.example.com/api/discovery/machines")
        XCTAssertEqual(box.request?.timeoutInterval, 5, "发现请求必须有 5 秒超时，避免阻塞监控循环")
        XCTAssertEqual(machines, [DiscoveredMachine(name: "win-group", identity: "WIN-PC（10.0.0.2）",
                                                    os: "windows", arch: "amd64",
                                                    agentVersion: "0.1.0", connectedForSec: 42,
                                                    key: "WIN-PC（10.0.0.2）")])
        XCTAssertEqual(machines[0].routeName, "WIN-PC（10.0.0.2）", "有唯一键时路由用它")
        XCTAssertEqual(machines[0].label, "WIN-PC（10.0.0.2）")
    }

    func testDiscoverDropsNamelessAndSkipsMissingFields() async throws {
        let body = """
        {"machines":[{"identity":"no-name"},{"name":"ok"}]}
        """.data(using: .utf8)!
        let discovery = RelayMachineDiscovery(
            relayURL: try XCTUnwrap(URL(string: "https://relay.example.com")),
            token: "C-test",
            fetch: { request in (body, makeResponse(200, request.url!)) })
        let machines = try await discovery.discoverMachines()
        XCTAssertEqual(machines.map(\.name), ["ok"])
        XCTAssertEqual(machines[0].identity, "")
    }

    func testDiscoverFailsOnNon200() async throws {
        let discovery = RelayMachineDiscovery(
            relayURL: try XCTUnwrap(URL(string: "https://relay.example.com")),
            token: "C-test",
            fetch: { request in (Data(), makeResponse(404, request.url!)) })
        do {
            _ = try await discovery.discoverMachines()
            XCTFail("非 200 应抛错")
        } catch let error as MachineDiscoveryError {
            guard case .httpStatus(404) = error else {
                return XCTFail("期望 httpStatus(404)，得到 \(error)")
            }
        }
    }

    func testDiscoverSendsMachineTokenHashesHeader() async throws {
        let box = RequestBox()
        let discovery = RelayMachineDiscovery(
            relayURL: try XCTUnwrap(URL(string: "https://relay.example.com")),
            token: "C-test",
            machineTokenHashes: ["hash-a", "hash-b"],
            fetch: { request in
                box.set(request)
                return (#"{"machines":[]}"#.data(using: .utf8)!, makeResponse(200, request.url!))
            })
        _ = try await discovery.discoverMachines()
        XCTAssertEqual(box.request?.value(forHTTPHeaderField: MachineTokenScope.headerName),
                       "hash-a,hash-b")
    }

    func testDiscoverOmitsEmptyMachineTokenHashesHeader() async throws {
        let box = RequestBox()
        let discovery = RelayMachineDiscovery(
            relayURL: try XCTUnwrap(URL(string: "https://relay.example.com")),
            token: "C-test",
            fetch: { request in
                box.set(request)
                return (#"{"machines":[]}"#.data(using: .utf8)!, makeResponse(200, request.url!))
            })
        _ = try await discovery.discoverMachines()
        XCTAssertNil(box.request?.value(forHTTPHeaderField: MachineTokenScope.headerName))
    }

    func testAliasFieldIsParsedAndPreferredAsLabel() async throws {
        let response = #"{"machines":[{"key":"WIN-PC（10.0.0.2）","name":"win-group","identity":"WIN-PC（10.0.0.2）","alias":"办公室Windows","os":"windows","arch":"amd64","agentVersion":"1","connectedForSec":5}]}"#
        let discovery = RelayMachineDiscovery(relayURL: URL(string: "wss://relay.example")!,
                                              token: "C-token") { request in
            (Data(response.utf8), HTTPURLResponse(url: request.url!, statusCode: 200,
                                                  httpVersion: nil, headerFields: nil)!)
        }
        let machines = try await discovery.discoverMachines()
        XCTAssertEqual(machines.count, 1)
        XCTAssertEqual(machines[0].alias, "办公室Windows")
        XCTAssertEqual(machines[0].label, "办公室Windows")
    }
}
