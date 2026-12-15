// MachineAliasesTests.swift
// 机器别名规范化与校验。

import XCTest
@testable import AdaControllerCore

final class MachineAliasesTests: XCTestCase {
    func testNormalizedTrimsAndTreatsBlankAsNil() {
        XCTAssertEqual(MachineAliases.normalized("  办公室  "), "办公室")
        XCTAssertNil(MachineAliases.normalized("   "))
        XCTAssertNil(MachineAliases.normalized(nil))
    }

    func testValidationRejectsEmptyTooLongAndControlCharacters() {
        XCTAssertNotNil(MachineAliases.validationError(""))
        XCTAssertNotNil(MachineAliases.validationError("   "))
        XCTAssertNil(MachineAliases.validationError(String(repeating: "机", count: 64)))
        XCTAssertNotNil(MachineAliases.validationError(String(repeating: "机", count: 65)))
        XCTAssertNotNil(MachineAliases.validationError("a\nb"))
        XCTAssertNotNil(MachineAliases.validationError("a\u{2028}b"))
        XCTAssertNil(MachineAliases.validationError("Windows 服务器"))
    }
}
