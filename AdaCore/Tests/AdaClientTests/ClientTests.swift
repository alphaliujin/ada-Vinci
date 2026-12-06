import XCTest
@testable import AdaProtocol
@testable import AdaTransport
@testable import AdaClient
import TestSupport

/// 有界信箱：acceptor handler 中的 OPEN 负载交给测试线程断言。
private actor PayloadBox {
    private var items: [Data] = []
    private var waiters: [CheckedContinuation<Data, Never>] = []

    func put(_ data: Data) {
        if waiters.isEmpty {
            items.append(data)
        } else {
            waiters.removeFirst().resume(returning: data)
        }
    }

    func take() async -> Data {
        if !items.isEmpty { return items.removeFirst() }
        return await withCheckedContinuation { waiters.append($0) }
    }
}

/// 假 relay：以 acceptor 角色接受 client 的 OPEN 并捕获负载；
/// 对 register 回 registered。OPEN 不属于 EVENT，只能经 acceptor handler 取得。
private final class FakeRelay {
    let session: Session
    let openReceived = XCTestExpectation(description: "relay 收到 OPEN")
    private let openBox = PayloadBox()

    init(transport: Transport) {
        let openReceived = openReceived
        let openBox = openBox
        session = Session(transport: transport, role: .acceptor, handler: { _, payload in
            await openBox.put(payload)
            openReceived.fulfill()
        })
    }

    /// 等待 register 并回 registered；等待有界。
    @discardableResult
    func acceptRegistration() async -> RegisterEvent? {
        switch await session.nextEvent(timeout: .seconds(2)) {
        case .event(let data):
            guard let reg = try? JSONDecoder().decode(RegisterEvent.self, from: data) else {
                XCTFail("register 负载无法解码")
                return nil
            }
            XCTAssertEqual(reg.role, "client")
            try? await session.sendEvent(Data(
                #"{"type":"registered","protoVersion":1,"attached":false}"#.utf8))
            return reg
        default:
            XCTFail("未收到 register")
            return nil
        }
    }

    /// 在测试已确认收到 OPEN 后取回并解析其负载。
    func nextOpen() async throws -> OpenPayload {
        try OpenPayload(json: await openBox.take())
    }

    func close() async { await session.close() }
}

final class ClientTests: XCTestCase {
    func testRegisterAndOpenExec() async throws {
        let (clientTr, relayTr) = await PipeTransport.pair()
        let relay = FakeRelay(transport: relayTr)
        let registration = Task { await relay.acceptRegistration() }
        let client = try await Client.connect(
            relayURL: URL(string: "https://relay.test")!, token: "tok",
            dialer: { _, _ in clientTr }, statusProbe: { _, _ in nil }, timeout: .seconds(2))
        await registration.value
        let ch = try await client.openExec(machine: "mac-mini")
        await fulfillment(of: [relay.openReceived], timeout: 2)
        let open = try await relay.nextOpen()
        XCTAssertEqual(open.type, .exec)
        XCTAssertEqual(open.target, "mac-mini")
        _ = ch
        await client.close(); await relay.close()
    }

    func testOpenForwardPayload() async throws {
        let (clientTr, relayTr) = await PipeTransport.pair()
        let relay = FakeRelay(transport: relayTr)
        let registration = Task { await relay.acceptRegistration() }
        let client = try await Client.connect(
            relayURL: URL(string: "https://relay.test")!, token: "tok",
            dialer: { _, _ in clientTr }, statusProbe: { _, _ in nil }, timeout: .seconds(2))
        await registration.value
        let ch = try await client.openForward(machine: "mac-mini", dialAddr: "127.0.0.1:3000")
        await fulfillment(of: [relay.openReceived], timeout: 2)
        let open = try await relay.nextOpen()
        XCTAssertEqual(open.type, .tcpForward)
        XCTAssertEqual(open.target, "mac-mini")
        XCTAssertEqual(open.dialAddr, "127.0.0.1:3000")
        _ = ch
        await client.close(); await relay.close()
    }

    func testConnectForwardsPrivateIP() async throws {
        let (clientTr, relayTr) = await PipeTransport.pair()
        let relay = FakeRelay(transport: relayTr)
        let registration = Task { await relay.acceptRegistration() }
        let client = try await Client.connect(
            relayURL: URL(string: "https://relay.test")!, token: "tok",
            dialer: { _, _ in clientTr }, statusProbe: { _, _ in nil },
            privateIP: "192.168.1.23", timeout: .seconds(2))
        let reg = await registration.value
        XCTAssertEqual(reg?.privateIP, "192.168.1.23")
        await client.close(); await relay.close()
    }
}
