import XCTest

final class StatusMenuFlowTests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    func testCompactMenuAndImageToolsSubmenu() {
        let app = launchMenu()
        XCTAssertTrue(app.menuItems["最近剪贴板"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.menuItems["开始截图…"].exists)
        XCTAssertFalse(app.menuItems["功能设置"].exists)
        XCTAssertFalse(app.menuItems["M1 截图编辑器…"].exists)
        capture("01-status-menu")

        app.menuItems["图片与文件工具"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).hover()
        XCTAssertTrue(app.menuItems["截图到独立编辑器…"].waitForExistence(timeout: 3), app.debugDescription)
        XCTAssertTrue(app.menuItems["上传所选文件…"].exists)
        XCTAssertFalse(app.menuItems["先在 Finder 中选中图片或文件"].isEnabled)
        capture("02-image-tools")
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey(.escape, modifierFlags: [])
    }

    func testEmptyLauncherCanOpenManagement() {
        let app = launchMenu()
        XCTAssertTrue(app.menuItems["应用启动器"].waitForExistence(timeout: 5))
        app.menuItems["应用启动器"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).hover()
        XCTAssertTrue(app.menuItems["尚未添加应用"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.menuItems["尚未添加应用"].isEnabled)
        app.menuItems["管理应用…"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        let settings = app.descendants(matching: .any).matching(identifier: "settings-page-launcher").firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5), app.debugDescription)
    }

    func testClipboardMenuItemOpensRecentPanel() {
        let app = launchMenu()
        let item = app.menuItems["最近剪贴板"]
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        let search = app.descendants(matching: .any).matching(identifier: "clipboard-search").firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 3), app.debugDescription)
    }

    private func launchMenu() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-mode", "--ui-test-open-menu",
                               "-feature.clipboard.enabled", "YES", "-feature.screenshot.enabled", "YES",
                               "-feature.launcher.enabled", "YES"]
        app.launch()
        return app
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
