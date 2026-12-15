import XCTest
@testable import AdaControllerCore
@testable import AdaControllerUI

final class ToolDisplayNameTests: XCTestCase {
    func testSystemKeepAwakeDisplayName() {
        XCTAssertEqual(ToolDisplayName.zh("mcp__ada__system_keep_awake"), "保持唤醒")
        XCTAssertEqual(ToolDisplayName.zh("system_keep_awake"), "保持唤醒")
    }
}
