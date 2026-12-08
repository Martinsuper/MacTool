import XCTest

final class PermissionsFlowTests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    func testPermissionCenterShowsAllStatesAndRefreshFeedback() {
        let app = launch()
        element("settings-sidebar-permissions", in: app).click()
        let refresh = element("permissions-refresh", in: app)
        XCTAssertTrue(refresh.waitForExistence(timeout: 5))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: refresh)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed)
        refresh.click()
        XCTAssertTrue(element("permissions-feedback", in: app).waitForExistence(timeout: 15))
        capture("permissions-default", app: app)
        for target in ["accessibility", "screenRecording", "finderAutomation"] {
            let status = element("permissions-\(target)-status", in: app)
            XCTAssertTrue(status.exists, "Missing state for \(target)")
            XCTAssertFalse(status.label.isEmpty)
        }
        let help = element("permissions-help", in: app)
        if !help.isHittable { app.scrollViews.firstMatch.swipeUp() }
        capture("permissions-bottom", app: app)
        XCTAssertTrue(help.exists)
        XCTAssertEqual(app.windows.count, 1)
    }

    func testScreenshotPermissionJumpPutsRequiredPermissionFirst() {
        let app = launch(targeted: true)
        XCTAssertTrue(element("permissions-context", in: app).waitForExistence(timeout: 5))
        let screen = element("permissions-screenRecording-status", in: app)
        let accessibility = element("permissions-accessibility-status", in: app)
        XCTAssertTrue(screen.waitForExistence(timeout: 5))
        XCTAssertLessThan(screen.frame.minY, accessibility.frame.minY)
        XCTAssertTrue(element("permissions-context", in: app).label.contains("截图需要"))
        capture("permissions-screenshot-context", app: app)
        element("settings-sidebar-appGeneral", in: app).click()
        element("settings-sidebar-permissions", in: app).click()
        XCTAssertFalse(element("permissions-context", in: app).exists, "Context should clear after leaving the page")
    }

    private func launch(targeted: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-mode", "--ui-test-open-settings", "enable-testing"]
        if targeted { app.launchArguments.append("--ui-test-screen-permission") }
        app.launch()
        XCTAssertTrue(element("settings-sidebar-permissions", in: app).waitForExistence(timeout: 5))
        return app
    }

    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func capture(_ name: String, app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
