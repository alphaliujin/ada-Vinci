import Foundation
import XCTest
import AdaProtocol
@testable import AdaControllerCore

final class MachineRouterTests: XCTestCase {
    func testCancelledCallPreservesSharedSession() async throws {
        let transport = RouterTransport()
        let relay = RouterRelay(transport: transport)
        let router = MachineRouter(relay: relay)
        addTeardownBlock {
            await router.shutdown()
            await relay.session.close()
        }

        _ = try await router.call(machine: "m", token: UUID(), tool: "exec",
                                  arguments: Data(#"{"command":"echo"}"#.utf8), onOutput: nil)
        let token = UUID()
        await router.cancel(machine: "m", token: token)
        do {
            _ = try await router.call(machine: "m", token: token, tool: "exec",
                                      arguments: Data(#"{"command":"echo"}"#.utf8), onOutput: nil)
            XCTFail("已取消的调用不应执行")
        } catch is CancellationError {}

        let statuses = await router.statuses(machines: ["m"])
        XCTAssertEqual(statuses.first?.state, .online)
        XCTAssertEqual(statuses.first?.channels, 1)
        let result = try await withTimeout {
            try await router.call(machine: "m", token: UUID(), tool: "exec",
                                  arguments: Data(#"{"command":"echo"}"#.utf8), onOutput: nil)
        }
        let object = try JSONSerialization.jsonObject(with: result) as? [String: Any]
        XCTAssertEqual(object?["exitCode"] as? Int, 0)
        let opens = await transport.openCount
        XCTAssertEqual(opens, 1, "后续调用必须复用原通道")
    }
    func testTaskCancellationOfInFlightCallDiscardsUnsynchronizedSession() async throws {
        let transport = RouterTransport(holdFirstCall: true)
        let relay = RouterRelay(transport: transport)
        let router = MachineRouter(relay: relay)
        addTeardownBlock {
            await router.shutdown()
            await relay.session.close()
        }
        let call = Task {
            try await router.call(machine: "m", token: UUID(), tool: "exec",
                                  arguments: Data(#"{"command":"echo"}"#.utf8), onOutput: nil)
        }
        let received = await waitUntil { await transport.toolCallCount == 1 }
        XCTAssertTrue(received)
        call.cancel()
        do {
            _ = try await call.value
            XCTFail("已取消的 Task 不应成功")
        } catch is CancellationError {}

        let statuses = await router.statuses(machines: ["m"])
        XCTAssertEqual(statuses.first?.channels, 0, "未读完响应的会话不能复用")
        let output = RouterOutput()
        _ = try await withTimeout {
            try await router.call(machine: "m", token: UUID(), tool: "exec",
                                  arguments: Data(#"{"command":"echo"}"#.utf8),
                                  onOutput: { _, data in output.append(data) })
        }
        XCTAssertTrue(output.data.isEmpty, "不能把已取消调用的残留输出交给后续调用")
        let opens = await transport.openCount
        XCTAssertEqual(opens, 2)
    }
}

private final class RouterOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()
    func append(_ data: Data) { lock.withLock { storage.append(data) } }
    var data: Data { lock.withLock { storage } }
}

private final class RouterRelay: RelayOpening, @unchecked Sendable {
    let session: Session

    init(transport: Transport) {
        session = Session(transport: transport, role: .initiator, handler: nil)
    }

    func openExec(machine: String) async throws -> Channel {
        try await session.openChannel(try OpenPayload(type: .exec, target: machine).json())
    }

    func openForward(machine: String, dialAddr: String) async throws -> Channel {
        throw RelayConnectionError.notConnected
    }
}

private actor RouterTransport: Transport {
    private var queue: [Data] = []
    private var waiter: CheckedContinuation<Data, Error>?
    private var closed = false
    private let holdFirstCall: Bool
    private var heldCall: (id: Any, channel: UInt32)?
    private(set) var openCount = 0
    private(set) var toolCallCount = 0

    init(holdFirstCall: Bool = false) {
        self.holdFirstCall = holdFirstCall
    }

    func send(_ data: Data) async throws {
        guard !closed else { throw TransportError.closed }
        let frame = try Frame.decode(data)
        if frame.kind == .open {
            openCount += 1
        } else if frame.kind == .close {
            enqueue(Frame(kind: .close, channel: frame.channel, payload: closeReasonData(.normal)).encode())
        } else if frame.kind == .data {
            let request = try JSONSerialization.jsonObject(with: frame.payload) as? [String: Any]
            guard let id = request?["id"] else { return }
            if request?["method"] as? String == "tools/call" {
                toolCallCount += 1
                if holdFirstCall, toolCallCount == 1 {
                    heldCall = (id, frame.channel)
                    return
                }
                if let heldCall {
                    let notification: [String: Any] = [
                        "jsonrpc": "2.0", "method": "ada/stdout",
                        "params": ["data": Data("old output".utf8).base64EncodedString()],
                    ]
                    var line = try JSONSerialization.data(withJSONObject: notification)
                    line.append(0x0a)
                    enqueue(Frame(kind: .data, channel: heldCall.channel, payload: line).encode())
                    var reply = try JSONSerialization.data(withJSONObject: [
                        "jsonrpc": "2.0", "id": heldCall.id,
                        "result": ["exitCode": 0, "truncated": false],
                    ])
                    reply.append(0x0a)
                    enqueue(Frame(kind: .data, channel: heldCall.channel, payload: reply).encode())
                    self.heldCall = nil
                }
            }
            let result: [String: Any] = request?["method"] as? String == "initialize"
                ? ["protocolVersion": "2025-06-18"]
                : ["exitCode": 0, "truncated": false]
            var response = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])
            response.append(0x0a)
            enqueue(Frame(kind: .data, channel: frame.channel, payload: response).encode())
        }
    }

    func receive() async throws -> Data {
        if !queue.isEmpty { return queue.removeFirst() }
        if closed { throw TransportError.closed }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func close() async {
        closed = true
        waiter?.resume(throwing: TransportError.closed)
        waiter = nil
    }

    private func enqueue(_ data: Data) {
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: data)
        } else {
            queue.append(data)
        }
    }
}
