// MachineNamesTests.swift
// 机器名规范化的契约测试：去空白、丢空项、按首次出现顺序去重。

import XCTest
@testable import AdaControllerCore

final class MachineNamesTests: XCTestCase {
    func testNormalizesAndPreservesFirstOccurrenceOrder() {
        XCTAssertEqual(
            MachineNames.normalized([" win-pc ", "mac-mini", "win-pc", "", "  ", "linux"]),
            ["win-pc", "mac-mini", "linux"])
    }

    func testEmptyInputStaysEmpty() {
        XCTAssertEqual(MachineNames.normalized([]), [])
        XCTAssertEqual(MachineNames.normalized(["", "   "]), [])
    }
}
