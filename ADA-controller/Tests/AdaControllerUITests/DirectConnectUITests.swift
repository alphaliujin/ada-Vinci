// DirectConnectUITests.swift
// 直连登录流程的 UI 验收：只使用 DEBUG 假验证器与隔离数据目录，不访问网络。

import XCTest

final class DirectConnectUITests: XCTestCase {
    private var app: XCUIApplication!
    private var supportDirectory: URL!

    override func setUpWithError() throws {
        continueAfterFailure = false
        supportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ada-controller-uitest-\(UUID().uuidString)",
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: supportDirectory,
                                                withIntermediateDirectories: true)
        app = XCUIApplication()
        app.launchEnvironment["ADA_CONTROLLER_UITEST"] = "1"
        app.launchEnvironment["ADA_CONTROLLER_SUPPORT"] = supportDirectory.path
    }

    override func tearDownWithError() throws {
        app?.terminate()
        if let supportDirectory {
            try? FileManager.default.removeItem(at: supportDirectory)
        }
    }

    // MARK: - 用例

    func testSuccessfulLoginWithoutRelayAddsOneRow() throws {
        launch(mode: "success")
        openDirectConnectSheet()

        let host = app.textFields["direct-host-field"]
        XCTAssertTrue(host.waitForExistence(timeout: 5))
        host.click()
        host.typeText("ui-test-host")

        let submit = app.buttons["direct-submit-button"]
        XCTAssertTrue(submit.isEnabled, "填写主机后应可提交")
        submit.click()

        let row = element("machine-row-ui-test-host")
        XCTAssertTrue(row.waitForExistence(timeout: 10),
                      "验证成功后直连机器应出现在侧栏")
        XCTAssertFalse(host.exists, "成功提交后登录表单应关闭")
        XCTAssertEqual(machineRowCount(), 1, "只应新增一台机器")
    }

    func testFailureKeepsSheetAndCancelLeavesListEmpty() throws {
        launch(mode: "failure")
        openDirectConnectSheet()

        let host = app.textFields["direct-host-field"]
        XCTAssertTrue(host.waitForExistence(timeout: 5))
        host.click()
        host.typeText("ui-test-host")
        app.buttons["direct-submit-button"].click()

        let error = app.staticTexts["direct-error-text"]
        XCTAssertTrue(error.waitForExistence(timeout: 10), "失败应就地展示错误")
        XCTAssertTrue(host.exists, "失败后表单应保留")
        XCTAssertEqual(machineRowCount(), 0, "失败不得新增机器")

        app.buttons["direct-cancel-button"].click()
        XCTAssertFalse(host.exists, "取消后表单应关闭")
        XCTAssertEqual(machineRowCount(), 0, "取消后仍不得新增机器")
    }

    func testCancelDuringVerificationPersistsNothing() throws {
        launch(mode: "slow")
        openDirectConnectSheet()

        let host = app.textFields["direct-host-field"]
        XCTAssertTrue(host.waitForExistence(timeout: 5))
        host.click()
        host.typeText("ui-test-host")
        app.buttons["direct-submit-button"].click()

        // 等待验证真正开始后再取消，避免自动化点击慢于 2 秒验证窗口。
        XCTAssertTrue(app.staticTexts["direct-verifying"].waitForExistence(timeout: 5),
                      "应显示正在验证")
        let cancel = app.buttons["direct-cancel-button"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 2))
        cancel.click()
        Thread.sleep(forTimeInterval: 3)

        XCTAssertEqual(machineRowCount(), 0, "取消后不得出现机器")
        XCTAssertEqual(persistedDirectMachineCount(), 0,
                       "取消后 config.json 不得包含直连机器")
    }

    /// 主机密钥变化：必须显式展示新指纹，用户确认「更新指纹并连接」后才登记。
    func testHostKeyChangeCanBeReplacedAfterConfirmation() throws {
        launch(mode: "hostKeyOnce")
        openDirectConnectSheet()

        let host = app.textFields["direct-host-field"]
        XCTAssertTrue(host.waitForExistence(timeout: 5))
        host.click()
        host.typeText("ui-test-host")
        app.buttons["direct-submit-button"].click()

        let update = app.buttons["更新指纹并连接"]
        XCTAssertTrue(update.waitForExistence(timeout: 10),
                      "检测到旧记录时应提示主机密钥已变化，而不是直接失败")
        update.click()

        XCTAssertTrue(element("machine-row-ui-test-host").waitForExistence(timeout: 10),
                      "确认新指纹后应完成登记")
        XCTAssertEqual(machineRowCount(), 1)
    }

    func testStaleSettingsSavePreservesDirectHosts() throws {
        launch(mode: "success")
        // 先打开设置窗口，形成「旧草稿」。
        openSettingsViaMenu()
        let saveButton = app.buttons["settings-save-button"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 5), "设置窗口应出现")

        openDirectConnectSheet()
        let host = app.textFields["direct-host-field"]
        XCTAssertTrue(host.waitForExistence(timeout: 5))
        host.click()
        host.typeText("ui-test-host")
        app.buttons["direct-submit-button"].click()
        XCTAssertTrue(element("machine-row-ui-test-host").waitForExistence(timeout: 10))

        // 用打开设置时形成的草稿保存：再次打开设置把窗口置前（主窗口可能遮挡它）。
        openSettingsViaMenu()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5), "应用应在前台")
        XCTAssertTrue(saveButton.waitForExistence(timeout: 5))
        // 菜单展开/收起的动画期间点击可能被菜单吞掉；等窗口真正可交互再点。
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertTrue(waitUntilHittable(saveButton, timeout: 10), "保存按钮应可点击")
        saveButton.click()
        XCTAssertTrue(app.staticTexts["settings-saved-label"].waitForExistence(timeout: 10),
                      "保存应成功并显示「已保存」")
        XCTAssertTrue(waitForPersistedDirectMachine("ui-test-host", timeout: 10),
                      "保存旧设置草稿后 config.json 仍应包含直连机器")
        XCTAssertTrue(element("machine-row-ui-test-host").waitForExistence(timeout: 5),
                      "保存旧设置草稿后直连机器应保留")
        XCTAssertEqual(machineRowCount(), 1)
    }

    // MARK: - 支撑

    /// 通过应用菜单「设置…」打开设置窗口。
    /// 直接发送 ⌘, 在部分环境会被系统「键盘」设置抢走并拉起 System Settings，
    /// 遮挡应用窗口导致后续点击落空；菜单项属于应用自身，不受此影响。
    private func openSettingsViaMenu() {
        let appMenu = app.menuBars.menuBarItems["ADA-controller"]
        XCTAssertTrue(appMenu.waitForExistence(timeout: 5), "应用菜单应存在")
        appMenu.click()
        let items = app.menuItems.matching(identifier: "设置…")
        XCTAssertTrue(items.firstMatch.waitForExistence(timeout: 5), "菜单应包含「设置…」")
        // 菜单中可能同时存在应用项与系统注入的同名项：只点可用的那一项。
        var clicked = false
        for index in 0..<items.count {
            let item = items.element(boundBy: index)
            if item.exists, item.isEnabled, item.isHittable {
                item.click()
                clicked = true
                break
            }
        }
        XCTAssertTrue(clicked, "应能点击应用的「设置…」菜单项")
    }

    private func launch(mode: String) {
        app.launchEnvironment["ADA_CONTROLLER_UITEST_SSH"] = mode
        // 忽略 macOS 保存的窗口状态：手工多实例操作后，应用可能恢复成「无窗口」。
        app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
        app.launch()
        app.activate()
    }

    private func openDirectConnectSheet() {
        // 侧栏可能因状态更新重建：每次点击前重新查询，避免持有 stale AX 元素。
        for _ in 0..<3 {
            let button = app.buttons["direct-connect-button"]
            guard button.waitForExistence(timeout: 5) else {
                XCTFail("侧栏应有直连按钮")
                return
            }
            button.click()
            if app.textFields["direct-host-field"].waitForExistence(timeout: 2) {
                return
            }
        }
        XCTFail("无法打开直连被控机表单")
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func waitUntilHittable(_ element: XCUIElement,
                                   timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.isHittable { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return element.isHittable
    }

    private func machineRowCount() -> Int {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "machine-row-"))
            .count
    }

    private func persistedDirectMachineCount() -> Int {
        let url = supportDirectory.appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let machines = object["directMachines"] as? [Any] else { return 0 }
        return machines.count
    }

    /// 轮询磁盘配置，确认保存结果保留直连机器。
    private func waitForPersistedDirectMachine(_ name: String,
                                               timeout: TimeInterval) -> Bool {
        let url = supportDirectory.appendingPathComponent("config.json")
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let data = try? Data(contentsOf: url),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let machines = object["directMachines"] as? [[String: Any]],
               machines.contains(where: { $0["name"] as? String == name }) {
                return true
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return false
    }
}
