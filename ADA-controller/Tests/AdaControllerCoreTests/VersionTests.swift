// VersionTests.swift
// AdaControllerCore 的骨架测试。
//
// 职责：验证核心层可被测试目标链接，并锁定版本常量契约
// （AdaControllerVersion.value == "0.1.0"）。后续任务在此目录补充
// 配置、密钥、参数构造、stream-json 解码等测试。

import XCTest
@testable import AdaControllerCore

final class VersionTests: XCTestCase {
    func testVersionValue() {
        XCTAssertEqual(AdaControllerVersion.value, "0.1.0")
    }
}
