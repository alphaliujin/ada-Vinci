import XCTest
import SwiftUI
import AppKit
@testable import AdaControllerUI

final class ComposerDraftSyncTests: XCTestCase {
    func testStaleBindingDoesNotClobberPendingLocalEdit() {
        var sync = ComposerDraftSynchronizer(initial: "")
        // 用户刚在 NSTextView 输入 "a"，异步写绑定还没执行；
        // 流式刷新带着旧绑定值 "" 重绘时不能覆盖输入框。
        XCTAssertNil(sync.externalText(forBinding: ""))
        sync.markBindingUpdated("a")
        XCTAssertNil(sync.externalText(forBinding: "a"))
    }

    func testExternalResetStillApplies() {
        var sync = ComposerDraftSynchronizer(initial: "")
        sync.markBindingUpdated("hello")
        XCTAssertEqual(sync.externalText(forBinding: ""), "")
        XCTAssertNil(sync.externalText(forBinding: ""))
    }

    func testExternalPrefillAppliesOnce() {
        var sync = ComposerDraftSynchronizer(initial: "")
        XCTAssertEqual(sync.externalText(forBinding: "prompt"), "prompt")
        XCTAssertNil(sync.externalText(forBinding: "prompt"))
    }

    func testLocalEditCommitsToBinding() {
        let box = Box()
        let coordinator = ComposerTextEditor.Coordinator(text: box.binding)
        let textView = NSTextView()
        textView.string = "draft"
        coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: textView))
        drainMainQueue()
        XCTAssertEqual(box.value, "draft")
        XCTAssertNil(coordinator.externalText(forBinding: "draft"))
    }

    func testExternalChangeCancelsPendingLocalEdit() {
        let box = Box()
        let coordinator = ComposerTextEditor.Coordinator(text: box.binding)
        let textView = NSTextView()
        textView.string = "local"
        coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: textView))
        box.value = "external"
        XCTAssertEqual(coordinator.externalText(forBinding: "external"), "external")
        drainMainQueue()
        XCTAssertEqual(box.value, "external")
    }

    private func drainMainQueue() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 1)
    }

    private final class Box {
        var value = ""
        var binding: Binding<String> {
            Binding(get: { self.value }, set: { self.value = $0 })
        }
    }
}
