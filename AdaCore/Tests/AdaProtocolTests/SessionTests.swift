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
}
