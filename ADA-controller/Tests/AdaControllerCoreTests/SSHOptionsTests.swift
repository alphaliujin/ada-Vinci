// SSHOptionsTests.swift
// ssh -o 取值渲染：空白/引号/反斜杠必须按 ssh_config 语法引用。

import Foundation
import XCTest
@testable import AdaControllerCore

final class SSHOptionsTests: XCTestCase {
    func testPlainValueIsUnchanged() {
        XCTAssertEqual(SSHOptions.value("/Users/me/.ssh/known_hosts"),
                       "/Users/me/.ssh/known_hosts")
        XCTAssertEqual(SSHOptions.option("ConnectTimeout", "10"), "ConnectTimeout=10")
    }

    func testWhitespaceIsQuoted() {
        XCTAssertEqual(SSHOptions.value("/Users/me/Library/Application Support/kh"),
                       "\"/Users/me/Library/Application Support/kh\"")
        XCTAssertEqual(SSHOptions.option("UserKnownHostsFile", "/tmp/a b"),
                       "UserKnownHostsFile=\"/tmp/a b\"")
    }

    func testQuotesAndBackslashesAreEscaped() {
        XCTAssertEqual(SSHOptions.value("a\"b"), "\"a\\\"b\"")
        XCTAssertEqual(SSHOptions.value("a\\b c"), "\"a\\\\b c\"")
    }
}
