import XCTest

/// 宿主统一设置页 UI 自动化验收：以隔离临时平台（--ui-test-open-host-settings
/// 测试缝，合成清单 + 临时管理记录）启动真实宿主设置窗，覆盖侧栏搜索/分组、
/// 三个宿主页、插件详情表单保存回路与停用引导。启用开关只读断言，不断言点击
/// 启停（启停链路由 Presenter 单元测试覆盖，且避免在验收中变更任何意图）。
final class HostSettingsFlowTests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    func testHostSettingsNavigationSearchAndFormSave() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-mode", "--ui-test-open-host-settings"]
        app.launch()

        // 默认停在「状态栏菜单」页：合成菜单组应出现（实时预览面板已移除）。
        XCTAssertTrue(
            element("host-settings-row-com.mactool.uitest.clipboard", in: app).waitForExistence(timeout: 10),
            app.debugDescription
        )
        XCTAssertTrue(staticText("测试剪贴板", in: app).exists)
        XCTAssertFalse(staticText("实时预览", in: app).exists)
        capture("host-settings-status-menu", app: app)

        // 侧栏搜索过滤：仅命中停用插件时，已启用行应消失。
        let search = element("host-settings-search", in: app)
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        focus(search, in: app)
        search.typeText("测试旧插件")
        let disabledRow = element("host-settings-row-com.mactool.uitest.old", in: app)
        XCTAssertTrue(disabledRow.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(
            element("host-settings-row-com.mactool.uitest.clipboard", in: app).waitForExistence(timeout: 1),
            "搜索过滤后已启用行不应出现"
        )

        // 停用插件详情：启用引导 + 页头开关为关（只读验收，不断言点击）。
        disabledRow.click()
        XCTAssertTrue(staticText("尚未启用", in: app).waitForExistence(timeout: 5), app.debugDescription)
        let disabledSwitch = element("host-settings-enable-switch", in: app)
        XCTAssertTrue(disabledSwitch.waitForExistence(timeout: 5))
        XCTAssertEqual(disabledSwitch.value as? Int, 0, "停用插件页头开关应为关")
        capture("host-settings-disabled", app: app)

        // 插件管理页：临时记录映射出行，含状态徽标与设置入口。
        sidebarHostPage("插件管理", in: app).click()
        XCTAssertTrue(
            staticTextContaining("测试剪贴板", in: app).waitForExistence(timeout: 10),
            app.debugDescription
        )
        capture("host-settings-management", app: app)

        // 权限与系统页：汇总标识符与主按钮在场，重新检测不另开窗。
        sidebarHostPage("权限与系统", in: app).click()
        let summary = element("host-permissions-summary", in: app)
        XCTAssertTrue(summary.waitForExistence(timeout: 5), app.debugDescription)
        let refresh = element("host-permissions-refresh", in: app)
        XCTAssertTrue(refresh.exists)
        refresh.click()
        // 应用另有一扇 1x1 隐藏窗（外观监听），按标题断言「设置」窗唯一即可。
        XCTAssertEqual(
            app.windows.matching(NSPredicate(format: "title == %@", "设置")).count, 1,
            "重新检测权限不应另开窗口"
        )
        capture("host-settings-permissions", app: app)

        // 状态栏菜单页：恢复默认入口在页头（不点击，避免改动测试缝配置）。
        sidebarHostPage("状态栏菜单", in: app).click()
        XCTAssertTrue(
            app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "恢复默认设置")).firstMatch
                .waitForExistence(timeout: 5),
            app.debugDescription
        )

        // 回到已启用测试插件：声明式表单可编辑并经自动保存落到临时设置存储。
        let searchAgain = element("host-settings-search", in: app)
        XCTAssertTrue(searchAgain.waitForExistence(timeout: 5))
        // 清空搜索：点搜索框自带的清除按钮（全选删除在中文输入法下不可靠）。
        let clearSearch = app.buttons.matching(NSPredicate(format: "label == %@", "清除搜索")).firstMatch
        XCTAssertTrue(clearSearch.waitForExistence(timeout: 5), app.debugDescription)
        clearSearch.click()
        let enabledRow = element("host-settings-row-com.mactool.uitest.clipboard", in: app)
        XCTAssertTrue(enabledRow.waitForExistence(timeout: 5), app.debugDescription)
        enabledRow.click()

        let enabledSwitch = element("host-settings-enable-switch", in: app)
        XCTAssertTrue(enabledSwitch.waitForExistence(timeout: 5))
        XCTAssertEqual(enabledSwitch.value as? Int, 1, "已启用插件页头开关应为开")

        XCTAssertTrue(staticText("暂停记录剪贴板", in: app).waitForExistence(timeout: 10), app.debugDescription)
        // 布尔字段的标识符直接落在开关元素上（AX 为 CheckBox）。
        let pauseSwitch = element("declarative-field-pauseRecording", in: app)
        XCTAssertTrue(pauseSwitch.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(pauseSwitch.value as? Int, 0)
        pauseSwitch.click()

        // 修改即自动保存（600ms 去抖；无还原/保存按钮）：等去抖落盘后切走再切回，
        // 开关应保持开启态（持久化生效）。
        Thread.sleep(forTimeInterval: 1.5)
        capture("host-settings-form-saved", app: app)
        element("host-settings-row-com.mactool.uitest.commandonly", in: app).click()
        XCTAssertTrue(staticTextContaining("设置在插件自己的窗口中", in: app).waitForExistence(timeout: 5), app.debugDescription)
        element("host-settings-row-com.mactool.uitest.clipboard", in: app).click()
        let pauseSwitchAfter = element("declarative-field-pauseRecording", in: app)
        XCTAssertTrue(pauseSwitchAfter.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(pauseSwitchAfter.value as? Int, 1, "自动保存后开关应保持开启态")

        // 仅命令插件：详情为引导卡而非空白。
        element("host-settings-row-com.mactool.uitest.commandonly", in: app).click()
        XCTAssertTrue(staticTextContaining("设置在插件自己的窗口中", in: app).waitForExistence(timeout: 5), app.debugDescription)

        app.terminate()
    }

    // MARK: - 元素定位

    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func staticText(_ label: String, in app: XCUIApplication) -> XCUIElement {
        app.staticTexts[label].firstMatch
    }

    private func staticTextContaining(_ fragment: String, in app: XCUIApplication) -> XCUIElement {
        // SwiftUI 文本元素内容在 AX 上常落在 value 而非 label，两者都查。
        app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", fragment, fragment)
        ).firstMatch
    }

    private func sidebarHostPage(_ title: String, in app: XCUIApplication) -> XCUIElement {
        staticText(title, in: app)
    }

    /// 聚焦文本框：先激活应用，再走元素级 AXPress 点击（不依赖几何命中，
    /// 桌面上其它窗口遮挡时坐标点击会落到别的应用）；焦点偶发未落定则重试。
    private func focus(_ field: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<4 {
            app.activate()
            field.click()
            let focused = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field
            )
            if XCTWaiter.wait(for: [focused], timeout: 2) == .completed { return }
        }
    }

    private func capture(_ name: String, app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
