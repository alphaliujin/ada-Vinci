import Foundation
import XCTest
import AdaProtocol
import AdaTransport
@testable import AdaControllerCore

/// 最小内存传输对，供 RelayConnection 注册测试使用。
private actor TestPipe: Transport {
    private var inbox: [Data] = []
    private var waiter: CheckedContinuation<Data, Error>?
    private var closed = false
    private weak var peer: TestPipe?

    static func pair() async -> (TestPipe, TestPipe) {
        let a = TestPipe()
        let b = TestPipe()
        await a.setPeer(b)
        await b.setPeer(a)
        return (a, b)
    }

    private func setPeer(_ p: TestPipe) { peer = p }

    func send(_ data: Data) async throws {
        guard !closed else { throw TransportError.closed }
        if let peer {
            await peer.deliver(data)
        }
    }

    private func deliver(_ data: Data) {
        guard !closed else { return }
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: data)
        } else {
            inbox.append(data)
        }
    }

    func receive() async throws -> Data {
        if !inbox.isEmpty { return inbox.removeFirst() }
        if closed { throw TransportError.closed }
        return try await withCheckedThrowingContinuation { continuation in
            if closed {
                continuation.resume(throwing: TransportError.closed)
            } else {
                waiter = continuation
            }
        }
    }

    func close() async {
        closed = true
        if let waiter {
            self.waiter = nil
            waiter.resume(throwing: TransportError.closed)
        }
        if let peer { await peer.closeFromPeer() }
    }

    private func closeFromPeer() {
        closed = true
        if let waiter {
            self.waiter = nil
            waiter.resume(throwing: TransportError.closed)
        }
    }
}

final class RelayConnectionTests: XCTestCase {
    func testRunRegistersWithMachineTokenHashes() async throws {
        let (clientTr, relayTr) = await TestPipe.pair()
        let relay = Session(transport: relayTr, role: .initiator, handler: nil)
        let connection = RelayConnection(
            relayURL: URL(string: "https://relay.test")!,
            token: "tok",
            clientType: "controller",
            machineTokenHashes: ["hash-a", "hash-b"],
            dialer: { _, _ in clientTr },
            statusProbe: { _, _ in nil },
            privateIPProvider: { nil },
            registerTimeout: .seconds(2))
        let task = Task { await connection.run() }

        switch await relay.nextEvent(timeout: .seconds(2)) {
        case .event(let data):
            let obj = (try JSONSerialization.jsonObject(with: data)) as? [String: Any]
            XCTAssertEqual(obj?["machineTokenHashes"] as? [String], ["hash-a", "hash-b"])
            try await relay.sendEvent(Data(
                #"{"type":"registered","protoVersion":1,"attached":false}"#.utf8))
        default:
            XCTFail("未收到 register")
        }

        await connection.stop()
        await task.value
        await relay.close()
    }
}
