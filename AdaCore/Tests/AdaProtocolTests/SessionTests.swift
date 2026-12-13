import XCTest
@testable import AdaProtocol
import TestSupport

final class SessionTests: XCTestCase {
    func testOpenAndRouteData() async throws {
        let (ta, tb) = await PipeTransport.pair()
        let accepted = expectation(description: "accepted")
        let initiator = Session(transport: ta, role: .initiator, handler: nil)
        let acceptor = Session(transport: tb, role: .acceptor) { ch, open in
            XCTAssertEqual(open, Data(#"{"type":"exec"}"#.utf8))
            Task {
                try await ch.write(Data("pong".utf8))
                await ch.close()
            }
            accepted.fulfill()
        }
        let ch = try await initiator.openChannel(Data(#"{"type":"exec"}"#.utf8))
        await fulfillment(of: [accepted], timeout: 2)

        var got = Data()
        while let chunk = try await ch.read() { got.append(chunk) }
        XCTAssertEqual(got, Data("pong".utf8))
        await initiator.close()
        await acceptor.close()
    }

    func testPendingEventsBounded() async throws {
        let (ta, tb) = await PipeTransport.pair()
        let initiator = Session(transport: ta, role: .initiator, handler: nil)
        let acceptor = Session(transport: tb, role: .acceptor, handler: nil)
        defer { Task { await initiator.close(); await acceptor.close() } }

        // 不消费 acceptor 的事件，灌到上限以上：会话必须关闭而不是无限缓存。
        for i in 0..<1100 {
            do {
                try await initiator.sendEvent(Data("e\(i)".utf8))
            } catch {
                break // acceptor 已关闭，写端报错属预期
            }
        }
        let closed = expectation(description: "acceptor closed")
        Task {
            await acceptor.waitClosed()
            closed.fulfill()
        }
        await fulfillment(of: [closed], timeout: 2)
    }

    func testCloseReasonSurfaces() async throws {
        let (ta, tb) = await PipeTransport.pair()
        let initiator = Session(transport: ta, role: .initiator, handler: nil)
        let acceptor = Session(transport: tb, role: .acceptor) { ch, _ in
            await ch.close(reason: .unknownMachine)
        }
        let ch = try await initiator.openChannel(Data())
        do {
            while let _ = try await ch.read() {}
            XCTFail("应抛 CloseError")
        } catch let e as CloseError {
            XCTAssertEqual(e.reason, .unknownMachine)
        }
        await initiator.close()
        await acceptor.close()
    }

    func testPingPongAndEvent() async throws {
        let (ta, tb) = await PipeTransport.pair()
        let a = Session(transport: ta, role: .initiator, handler: nil)
        let b = Session(transport: tb, role: .acceptor, handler: nil)
        try await b.ping(timeout: .seconds(1))
        try await a.sendEvent(Data(#"{"type":"attach","client":"c1","channels":1}"#.utf8))
        switch await b.nextEvent(timeout: .seconds(1)) {
        case .event(let d): XCTAssertTrue(String(decoding: d, as: UTF8.self).contains("attach"))
        default: XCTFail("未收到事件")
        }
        await a.close(); await b.close()
    }

    func testPingTimeout() async throws {
        let (ta, tb) = await PipeTransport.pair()
        // 对端保持存活但无人应答 PING（不创建 Session），走超时路径。
        defer { withExtendedLifetime(tb) {} }
        let a = Session(transport: ta, role: .initiator, handler: nil)
        do {
            try await a.ping(timeout: .milliseconds(100))
            XCTFail("应超时")
        } catch SessionError.pingTimeout {
        }
        await a.close()
    }

    /// §4：任意 PONG 都是存活信号——payload 与本端 PING nonce 不同（长度也不同）也必须满足等待。
    func testPongWithDifferentPayloadStillSatisfiesPing() async throws {
        let (ta, tb) = await PipeTransport.pair()
        let a = Session(transport: ta, role: .initiator, handler: nil)
        defer { withExtendedLifetime(tb) {} }
        // 对端收到 PING 后回一个 payload 完全不同的 PONG（Go proto.Session 只看通道）。
        Task {
            if let data = try? await tb.receive() {
                let frame = try? Frame.decode(data)
                XCTAssertEqual(frame?.kind, .ping)
                try? await tb.send(Frame(kind: .pong, payload: Data([0xde, 0xad])).encode())
            }
        }
        try await a.ping(timeout: .seconds(2))
        await a.close()
    }

    func testWriteSlicedDataPreservesBytes() async throws {
        let (ta, tb) = await PipeTransport.pair()
        let initiator = Session(transport: ta, role: .initiator, handler: nil)
        let received = expectation(description: "received")
        let box = LockedData()
        let acceptor = Session(transport: tb, role: .acceptor) { ch, _ in
            Task {
                var data = Data()
                do {
                    while let chunk = try await ch.read() { data.append(chunk) }
                } catch {}
                box.set(data)
                received.fulfill()
            }
        }
        let ch = try await initiator.openChannel(Data())
        let base = Data((0..<64).map { UInt8($0) })
        let slice = base[10..<50]
        XCTAssertEqual(slice.startIndex, 10)
        try await ch.write(slice)
        await ch.close()
        await fulfillment(of: [received], timeout: 2)
        XCTAssertEqual(box.get(), base[10..<50])
        await initiator.close()
        await acceptor.close()
    }

    func testOpenChannelRejectsOversizePayload() async throws {
        let (ta, tb) = await PipeTransport.pair()
        let session = Session(transport: ta, role: .initiator, handler: nil)
        let oversize = Data(repeating: 0x61, count: maxPayload + 1)
        do {
            _ = try await session.openChannel(oversize)
            XCTFail("应抛 ProtocolError.tooLarge")
        } catch let e as ProtocolError {
            XCTAssertEqual(e, .tooLarge)
        }
        await session.close()
        _ = tb
    }

    func testSendEventRejectsOversizePayload() async throws {
        let (ta, tb) = await PipeTransport.pair()
        let session = Session(transport: ta, role: .initiator, handler: nil)
        let oversize = Data(repeating: 0x62, count: maxPayload + 1)
        do {
            try await session.sendEvent(oversize)
            XCTFail("应抛 ProtocolError.tooLarge")
        } catch let e as ProtocolError {
            XCTAssertEqual(e, .tooLarge)
        }
        await session.close()
        _ = tb
    }

    func testHandlerErrorRejectsChannel() async throws {
        let (ta, tb) = await PipeTransport.pair()
        let initiator = Session(transport: ta, role: .initiator, handler: nil)
        let acceptor = Session(transport: tb, role: .acceptor) { _, _ in
            throw HandlerTestError.boom
        }
        let ch = try await initiator.openChannel(Data())
        do {
            while let _ = try await ch.read() {}
            XCTFail("应抛 CloseError")
        } catch let e as CloseError {
            XCTAssertEqual(e.reason, .rejected)
        }
        await initiator.close()
        await acceptor.close()
    }

    func testStaleHandlerErrorDoesNotRemoveReusedChannelID() async throws {
        let (ta, tb) = await PipeTransport.pair()
        let session = Session(transport: ta, role: .initiator, handler: nil)
        let ch = try await session.openChannel(Data())
        let decoy = Channel(id: ch.id, session: session)

        // 旧通道已按双方关闭从表中移除、同 ID 新通道已注册后，晚到的错误路径仍持有旧实例。
        await session.removeChannelIfBothClosed(ch.id, ifIdenticalTo: decoy)

        let got = expectation(description: "data delivered")
        let box = LockedData()
        Task {
            do {
                if let d = try await ch.read() { box.set(d) }
            } catch {}
            got.fulfill()
        }
        let payload = Data("still-routed".utf8)
        try await tb.send(Frame(kind: .data, channel: ch.id, payload: payload).encode())
        await fulfillment(of: [got], timeout: 2)
        XCTAssertEqual(box.get(), payload)
        await session.close()
    }
}

private enum HandlerTestError: Error {
    case boom
}

private final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Data()

    func set(_ data: Data) {
        lock.lock()
        value = data
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
