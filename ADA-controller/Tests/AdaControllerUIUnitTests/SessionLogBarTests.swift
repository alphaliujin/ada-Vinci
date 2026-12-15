// SessionLogBarTests.swift
// 输入框下方会话日志进度条的阈值与填充比例。

import XCTest
@testable import AdaControllerUI

final class SessionLogBarTests: XCTestCase {
    func testProgressLevelThresholds() {
        XCTAssertEqual(SessionLogBar.level(for: 0), .normal)
        XCTAssertEqual(SessionLogBar.level(for: 0.7499), .normal)
        XCTAssertEqual(SessionLogBar.level(for: 0.75), .warning)
        XCTAssertEqual(SessionLogBar.level(for: 0.9499), .warning)
        XCTAssertEqual(SessionLogBar.level(for: 0.95), .critical)
        XCTAssertEqual(SessionLogBar.level(for: 1.0), .critical)
        XCTAssertEqual(SessionLogBar.level(for: 1.0001), .overflow)
    }

    func testFillFractionClampsToUnitRange() {
        XCTAssertEqual(SessionLogBar.fillFraction(for: -0.2), 0)
        XCTAssertEqual(SessionLogBar.fillFraction(for: 0.5), 0.5)
        XCTAssertEqual(SessionLogBar.fillFraction(for: 1.5), 1)
    }
}
