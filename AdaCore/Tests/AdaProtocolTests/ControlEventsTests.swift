import XCTest
@testable import AdaProtocol

final class ControlEventsTests: XCTestCase {
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    func testRegisterEventWireFormat() throws {
        var ev = RegisterEvent(role: "agent", machineName: "mac-mini")
        ev.hostname = "mini.local"
        ev.os = "macos"
        ev.arch = "arm64"
        ev.agentVersion = "1.2.3"
        let obj = try JSONSerialization.jsonObject(with: encoder.encode(ev)) as! [String: Any]
        XCTAssertEqual(obj["type"] as? String, "register")
        XCTAssertEqual(obj["protoVersion"] as? Int, 1)
        XCTAssertEqual(obj["role"] as? String, "agent")
        XCTAssertEqual(obj["machineName"] as? String, "mac-mini")
        XCTAssertEqual(obj["hostname"] as? String, "mini.local")
        XCTAssertEqual(obj["os"] as? String, "macos")
        XCTAssertEqual(obj["arch"] as? String, "arm64")
        XCTAssertEqual(obj["agentVersion"] as? String, "1.2.3")
    }

    func testClientRegisterOmitsEmptyFields() throws {
        let ev = RegisterEvent(role: "client", machineName: "")
        let obj = try JSONSerialization.jsonObject(with: encoder.encode(ev)) as! [String: Any]
        XCTAssertNil(obj["machineName"])
        XCTAssertNil(obj["hostname"])
        XCTAssertNil(obj["privateIP"])
        XCTAssertNil(obj["clientType"])
    }

    func testClientRegisterCarriesPrivateIP() throws {
        var ev = RegisterEvent(role: "client", machineName: "")
        ev.privateIP = "192.168.1.23"
        let obj = try JSONSerialization.jsonObject(with: encoder.encode(ev)) as! [String: Any]
        XCTAssertEqual(obj["privateIP"] as? String, "192.168.1.23")
    }

    func testClientRegisterCarriesClientType() throws {
        var ev = RegisterEvent(role: "client", machineName: "")
        ev.clientType = "helper"
        let obj = try JSONSerialization.jsonObject(with: encoder.encode(ev)) as! [String: Any]
        XCTAssertEqual(obj["clientType"] as? String, "helper")

        let untyped = RegisterEvent(role: "client", machineName: "")
        let plain = try JSONSerialization.jsonObject(with: encoder.encode(untyped)) as! [String: Any]
        XCTAssertNil(plain["clientType"], "未设置类型时不应出现在线上格式")
    }

    func testRegisteredAndAttachDecode() throws {
        let reg = try decoder.decode(RegisteredEvent.self, from: Data(
            #"{"type":"registered","protoVersion":1,"machineName":"web","attached":true}"#.utf8))
        XCTAssertEqual(reg.machineName, "web")
        XCTAssertTrue(reg.attached)
        let attach = try decoder.decode(AttachEvent.self, from: Data(
            #"{"type":"attach","client":"c1","channels":2}"#.utf8))
        XCTAssertEqual(attach.client, "c1")
        XCTAssertEqual(attach.channels, 2)
        let detach = try decoder.decode(DetachEvent.self, from: Data(#"{"type":"detach","client":"c1"}"#.utf8))
        XCTAssertEqual(detach.client, "c1")
        let err = try decoder.decode(ErrorEvent.self, from: Data(
            #"{"type":"error","code":"VERSION_MISMATCH","supported":[1]}"#.utf8))
        XCTAssertEqual(err.code, "VERSION_MISMATCH")
        XCTAssertEqual(err.supported, [1])
    }

    func testOpenPayloadExecAndForward() throws {
        let exec = try OpenPayload(json: Data(#"{"type":"exec","target":"web"}"#.utf8))
        XCTAssertEqual(exec.type, .exec)
        XCTAssertEqual(exec.target, "web")
        let fwd = try OpenPayload(json: Data(
            #"{"type":"tcp-forward","target":"web","dialAddr":"127.0.0.1:3000"}"#.utf8))
        XCTAssertEqual(fwd.type, .tcpForward)
        XCTAssertEqual(fwd.dialAddr, "127.0.0.1:3000")
    }

    func testOpenPayloadRejectsUnknownType() {
        XCTAssertThrowsError(try OpenPayload(json: Data(#"{"type":"pty"}"#.utf8)))
    }

    func testOpenPayloadEncodingKeepsTargetAndDialAddr() throws {
        let p = OpenPayload(type: .tcpForward, target: "web", dialAddr: "127.0.0.1:3000")
        let obj = try JSONSerialization.jsonObject(with: p.json()) as! [String: Any]
        XCTAssertEqual(obj["type"] as? String, "tcp-forward")
        XCTAssertEqual(obj["target"] as? String, "web")
        XCTAssertEqual(obj["dialAddr"] as? String, "127.0.0.1:3000")
    }
}
