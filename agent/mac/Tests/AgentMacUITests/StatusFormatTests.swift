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

    func testBytesMatchGoFormat() {
        XCTAssertEqual(StatusFormat.bytes(0), "0 B")
        XCTAssertEqual(StatusFormat.bytes(-1), "0 B")
        XCTAssertEqual(StatusFormat.bytes(1023), "1023 B")
        XCTAssertEqual(StatusFormat.bytes(1024), "1.0 KiB")
        XCTAssertEqual(StatusFormat.bytes(1_572_864), "1.5 MiB")
        // 边界：恰好 1 MiB 进位；1 MiB-1 仍留在 KiB 且四舍五入到 1024.0。
        XCTAssertEqual(StatusFormat.bytes(1_048_576), "1.0 MiB")
        XCTAssertEqual(StatusFormat.bytes(1_048_575), "1024.0 KiB")
    }

    func testLogLineFormat() {
        let date = Date(timeIntervalSince1970: 0)
        let utc = TimeZone(secondsFromGMT: 0)!
        XCTAssertEqual(StatusFormat.logLine(LogEntry(date: date, level: .info, text: "hi"), timeZone: utc),
                       "00:00:00  hi")
        XCTAssertEqual(StatusFormat.logLine(LogEntry(date: date, level: .warn, text: "hi"), timeZone: utc),
                       "00:00:00  警告  hi")
        XCTAssertEqual(StatusFormat.logLine(LogEntry(date: date, level: .error, text: "hi"), timeZone: utc),
                       "00:00:00  错误  hi")
    }
}
