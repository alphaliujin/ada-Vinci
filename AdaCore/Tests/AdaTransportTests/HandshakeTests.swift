import XCTest
@testable import AdaProtocol
@testable import AdaTransport
import TestSupport

final class HandshakeTests: XCTestCase {
    func testRegistersAndReturnsEvent() async throws {
        let (clientTr, relayTr) = await PipeTransport.pair()
        let relay = Session(transport: relayTr, role: .initiator, handler: nil)
        Task {
            switch await relay.nextEvent(timeout: .seconds(2)) {
            case .event(let data):
                let reg = try! JSONDecoder().decode(RegisterEvent.self, from: data)
                XCTAssertEqual(reg.role, "agent")
                XCTAssertEqual(reg.machineName, "mac-mini")
                try! await relay.sendEvent(Data(
                    #"{"type":"registered","protoVersion":1,"machineName":"mac-mini","attached":false}"#.utf8))
            default: XCTFail("未收到 register")
            }
        }
        let (session, reg) = try await Handshake.connectAndRegister(
            baseURL: URL(string: "https://relay.test")!,
            endpoint: "agent", token: "tok", role: "agent",
            machineName: "mac-mini", handler: nil,
            dialer: { _, _ in clientTr },
            statusProbe: { _, _ in nil },
            timeout: .seconds(2))
        XCTAssertEqual(reg.machineName, "mac-mini")
        await session.close(); await relay.close()
    }

    func testMalformedRegisteredClosesSession() async throws {
        let (clientTr, relayTr) = await PipeTransport.pair()
        let relay = Session(transport: relayTr, role: .initiator, handler: nil)
        Task {
            _ = await relay.nextEvent(timeout: .seconds(2))
            try? await relay.sendEvent(Data(#"{"type":"registered"}"#.utf8))
        }
        do {
            _ = try await Handshake.connectAndRegister(
                baseURL: URL(string: "https://relay.test")!, endpoint: "agent",
                token: "tok", role: "agent", machineName: "m", handler: nil,
                dialer: { _, _ in clientTr },
                statusProbe: { _, _ in nil },
                timeout: .seconds(2))
            XCTFail("应抛解码错误")
        } catch {
            // 预期：registered 负载无法解码
        }
        do {
            try await clientTr.send(Data([0]))
            XCTFail("握手失败后应关闭传输")
        } catch TransportError.closed {
            // 预期：会话已关闭并释放传输
        } catch {
            XCTFail("错误类型: \(error)")
        }
        await relay.close()
    }

    func testClientRegistrationFillsOnlyHostname() async throws {
        let (clientTr, relayTr) = await PipeTransport.pair()
        let relay = Session(transport: relayTr, role: .initiator, handler: nil)
        Task {
            switch await relay.nextEvent(timeout: .seconds(2)) {
            case .event(let data):
                let obj = (try! JSONSerialization.jsonObject(with: data)) as! [String: Any]
                XCTAssertEqual(obj["role"] as? String, "client")
                XCTAssertNil(obj["machineName"])
                XCTAssertNotNil(obj["hostname"])
                XCTAssertNil(obj["os"])
                XCTAssertNil(obj["arch"])
                XCTAssertNil(obj["agentVersion"])
                try! await relay.sendEvent(Data(
                    #"{"type":"registered","protoVersion":1,"attached":false}"#.utf8))
            default: XCTFail("未收到 register")
            }
        }
        let (session, _) = try await Handshake.connectAndRegister(
            baseURL: URL(string: "https://relay.test")!, endpoint: "client",
            token: "tok", role: "client", machineName: "", handler: nil,
            dialer: { _, _ in clientTr },
            statusProbe: { _, _ in nil },
            timeout: .seconds(2))
        await session.close(); await relay.close()
    }

    func testVersionMismatchIsFatal() async {
        let (clientTr, relayTr) = await PipeTransport.pair()
        let relay = Session(transport: relayTr, role: .initiator, handler: nil)
        Task {
            _ = await relay.nextEvent(timeout: .seconds(2))
            try? await relay.sendEvent(Data(
                #"{"type":"error","code":"VERSION_MISMATCH","supported":[1]}"#.utf8))
        }
        do {
            _ = try await Handshake.connectAndRegister(
                baseURL: URL(string: "https://relay.test")!, endpoint: "agent",
                token: "tok", role: "agent", machineName: "m", handler: nil,
                dialer: { _, _ in clientTr },
                statusProbe: { _, _ in nil },
                timeout: .seconds(2))
            XCTFail("应抛致命错误")
        } catch HandshakeError.versionMismatch {
            // 预期：版本不兼容为致命错误
        } catch {
            XCTFail("错误类型: \(error)")
        }
        await relay.close()
    }

    func testEndpointURLMapsSchemesAndJoinsPath() {
        XCTAssertEqual(
            Handshake.endpointURL(URL(string: "https://relay.test")!, "agent").absoluteString,
            "wss://relay.test/agent")
        XCTAssertEqual(
            Handshake.endpointURL(URL(string: "http://relay.test/")!, "client").absoluteString,
            "ws://relay.test/client")
        XCTAssertEqual(
            Handshake.endpointURL(URL(string: "https://relay.test/base/")!, "agent").absoluteString,
            "wss://relay.test/base/agent")
    }

    func testClientSessionCanOpenChannel() async throws {
        let (clientTr, relayTr) = await PipeTransport.pair()
        Task {
            let regFrame = try! Frame.decode(try! await relayTr.receive())
            XCTAssertEqual(regFrame.kind, .event)
            let reg = try! JSONDecoder().decode(RegisterEvent.self, from: regFrame.payload)
            XCTAssertEqual(reg.role, "client")
            try! await relayTr.send(Frame(kind: .event, payload: Data(
                #"{"type":"registered","protoVersion":1,"attached":false}"#.utf8)).encode())
        }
        let (session, _) = try await Handshake.connectAndRegister(
            baseURL: URL(string: "https://relay.test")!, endpoint: "client",
            token: "tok", role: "client", machineName: "", handler: nil,
            dialer: { _, _ in clientTr },
            statusProbe: { _, _ in nil },
            timeout: .seconds(2))
        // §6.1：client 连接上只有 client 发起 OPEN，因此 Session 必须是 initiator。
        let openPayload = Data(#"{"type":"exec","target":"web"}"#.utf8)
        _ = try await session.openChannel(openPayload)
        let openFrame = try Frame.decode(try await relayTr.receive())
        XCTAssertEqual(openFrame.kind, .open)
        XCTAssertNotEqual(openFrame.channel, 0)
        let open = try OpenPayload(json: openFrame.payload)
        XCTAssertEqual(open.type, .exec)
        XCTAssertEqual(open.target, "web")
        await session.close(); await relayTr.close()
    }

    func testSendFailureProbesFor401() async {
        do {
            _ = try await Handshake.connectAndRegister(
                baseURL: URL(string: "https://relay.test")!, endpoint: "agent",
                token: "bad", role: "agent", machineName: "m", handler: nil,
                dialer: { _, _ in FailingSendTransport() },
                statusProbe: { _, _ in 401 },
                timeout: .seconds(1))
            XCTFail("应抛致命错误")
        } catch HandshakeError.unauthorized(let status) {
            XCTAssertEqual(status, 401)
        } catch {
            XCTFail("错误类型: \(error)")
        }
    }

    func testMachineMismatchIsFatal() async {
        let (clientTr, relayTr) = await PipeTransport.pair()
        let relay = Session(transport: relayTr, role: .initiator, handler: nil)
        Task {
            _ = await relay.nextEvent(timeout: .seconds(2))
            try? await relay.sendEvent(Data(
                #"{"type":"error","code":"MACHINE_MISMATCH"}"#.utf8))
        }
        do {
            _ = try await Handshake.connectAndRegister(
                baseURL: URL(string: "https://relay.test")!, endpoint: "agent",
                token: "tok", role: "agent", machineName: "m", handler: nil,
                dialer: { _, _ in clientTr },
                statusProbe: { _, _ in nil },
                timeout: .seconds(2))
            XCTFail("应抛致命错误")
        } catch HandshakeError.machineMismatch {
            // 预期：机器名不符为致命错误
        } catch {
            XCTFail("错误类型: \(error)")
        }
        await relay.close()
    }

    func testAuthFailureIsFatal() async {
        do {
            _ = try await Handshake.connectAndRegister(
                baseURL: URL(string: "https://relay.test")!, endpoint: "agent",
                token: "bad", role: "agent", machineName: "m", handler: nil,
                dialer: { _, _ in throw TransportError.closed },
                statusProbe: { _, _ in 401 },
                timeout: .seconds(1))
            XCTFail("应抛致命错误")
        } catch HandshakeError.unauthorized(let status) {
            XCTAssertEqual(status, 401)
        } catch {
            XCTFail("错误类型: \(error)")
        }
    }
}

/// 写入立即失败的传输桩：模拟 WSS 升级被拒时 send 路径抛错（此时 dialer 已成功返回）。
private final class FailingSendTransport: Transport, @unchecked Sendable {
    func send(_ data: Data) async throws { throw TransportError.closed }
    func receive() async throws -> Data { throw TransportError.closed }
    func close() async {}
}
