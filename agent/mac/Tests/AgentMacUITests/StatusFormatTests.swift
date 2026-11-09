import XCTest
@testable import AgentMacUI
import AgentMac

final class StatusFormatTests: XCTestCase {
    func testRelayTexts() {
        XCTAssertEqual(StatusFormat.relayText(.connecting), "连接中")
        XCTAssertEqual(StatusFormat.relayText(.connected), "已连接")
        XCTAssertEqual(StatusFormat.relayText(.reconnecting), "重连中")
        XCTAssertEqual(StatusFormat.relayText(.stopped), "已停止")
    }

    func testAttachedTexts() {
        XCTAssertEqual(StatusFormat.attachedText(0), "未接入")
        XCTAssertEqual(StatusFormat.attachedText(2), "已接入（2）")
    }

    func testBytesFormattingNonEmpty() {
        XCTAssertFalse(StatusFormat.bytes(0).isEmpty)
        XCTAssertFalse(StatusFormat.bytes(1_048_576).isEmpty)
    }
}
