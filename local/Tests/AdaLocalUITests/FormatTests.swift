import XCTest
@testable import AdaLocalUI
import AdaLocalCore

final class FormatTests: XCTestCase {
    func testRelayStates() {
        XCTAssertEqual(LocalFormat.relay(.connected), "已连接")
        XCTAssertEqual(LocalFormat.relay(.reconnecting), "重连中")
        XCTAssertEqual(LocalFormat.relay(.failed), "失败")
    }

    func testMachineStates() {
        XCTAssertEqual(LocalFormat.machineState(.online), "在线")
        XCTAssertEqual(LocalFormat.machineState(.offline), "离线")
        XCTAssertEqual(LocalFormat.machineState(.unknown), "未知")
    }

    func testForwardLine() {
        let status = ForwardStatus(listenPort: 3000, machine: "win-pc",
                                   dialAddr: "127.0.0.1:5432", activeConnections: 2)
        XCTAssertEqual(LocalFormat.forward(status), "3000 → win-pc 127.0.0.1:5432（2）")
    }
}
