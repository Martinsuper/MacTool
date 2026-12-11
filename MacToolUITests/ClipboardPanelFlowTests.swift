import AppKit
import XCTest

final class ClipboardPanelFlowTests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    func testCompactHoverAndStationaryScrollUpdatePreview() {
        let app = launchPanel()
        let first = element("clipboard-entry-fixture-0", app)
        XCTAssertTrue(first.waitForExistence(timeout: 5), app.debugDescription)
        first.hover()
        XCTAssertTrue(preview("正文-0\n完整预览内容", app).waitForExistence(timeout: 3), app.debugDescription)

        let second = element("clipboard-entry-fixture-1", app)
        second.hover()
        XCTAssertTrue(preview("正文-1\n完整预览内容", app).waitForExistence(timeout: 3), app.debugDescription)

        // scroll() leaves the pointer at the row; content moves beneath it.
        second.scroll(byDeltaX: 0, deltaY: -120)
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let values = self.element("clipboard-preview", app).staticTexts.allElementsBoundByIndex.map { ($0.value as? String) ?? $0.label }
            return values.contains { $0.hasPrefix("正文-") && $0 != "正文-1\n完整预览内容" }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed, app.debugDescription)

        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "compact-hover-preview"
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testKeyboardPreviewAndFullHistoryBatchSelection() {
        let app = launchPanel()
        let search = element("clipboard-search", app)
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        element("clipboard-entry-fixture-0", app).hover()
        search.click()
        search.typeKey(.upArrow, modifierFlags: [])
        XCTAssertTrue(preview("正文-0\n完整预览内容", app).waitForExistence(timeout: 3), app.debugDescription)
        search.typeKey(.downArrow, modifierFlags: [])
        XCTAssertTrue(preview("正文-1\n完整预览内容", app).waitForExistence(timeout: 3), app.debugDescription)

        element("clipboard-show-full-history", app).click()
        XCTAssertTrue(element("clipboard-full-history-title", app).waitForExistence(timeout: 3), app.debugDescription)
        element("clipboard-entry-fixture-0", app).click()
        struct AppBox: @unchecked Sendable { let app: XCUIApplication }
        let appBox = AppBox(app: app)
        XCUIElement.perform(withKeyModifiers: .command) {
            appBox.app.descendants(matching: .any).matching(identifier: "clipboard-entry-fixture-1").firstMatch.click()
        }
        XCTAssertEqual(app.descendants(matching: .outlineRow).matching(NSPredicate(format: "selected == true")).count, 2, app.debugDescription)
        element("clipboard-entry-fixture-2", app).hover()
        XCTAssertTrue(preview("正文-2\n完整预览内容", app).waitForExistence(timeout: 3), app.debugDescription)
        element("clipboard-history-actions", app).click()
        XCTAssertTrue(app.menuItems["合并复制所选文字"].isEnabled, app.debugDescription)
    }

    func testImagePreviewInRecentList() {
        let app = launchPanel()
        let filter = element("clipboard-kind-filter", app)
        XCTAssertTrue(filter.waitForExistence(timeout: 5))
        filter.click()
        app.menuItems["图片"].click()
        XCTAssertTrue(app.images.matching(identifier: "clipboard-preview-content").firstMatch.waitForExistence(timeout: 3), app.debugDescription)
    }

    func testSingleClickCopiesRecentEntry() {
        let app = launchPanel()
        let row = element("clipboard-entry-fixture-1", app)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        assertSingleClickCopies("正文-1\n完整预览内容", row: row, app: app)
    }

    func testSingleClickCopiesQuickPhraseCandidate() {
        let app = launchPanel(extraArguments: ["--ui-test-seed-quick-phrase"])
        let search = element("clipboard-search", app)
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        UITestTextInput.paste("ABC", into: search)
        let row = element("quick-phrase-result-1", app)
        XCTAssertTrue(row.waitForExistence(timeout: 3))
        assertSingleClickCopies("beta", row: row, app: app)
    }

    private func assertSingleClickCopies(_ text: String, row: XCUIElement, app: XCUIApplication) {
        let board = NSPasteboard.general
        let snapshot = board.pasteboardItems?.map { item in
            item.types.reduce(into: [NSPasteboard.PasteboardType: Data]()) { $0[$1] = item.data(forType: $1) }
        } ?? []
        defer {
            board.clearContents()
            let items = snapshot.map { formats in
                let item = NSPasteboardItem()
                for (type, data) in formats { item.setData(data, forType: type) }
                return item
            }
            if !items.isEmpty { board.writeObjects(items) }
        }
        row.click()
        let copied = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in board.string(forType: .string) == text }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [copied], timeout: 3), .completed, "One click must copy the clicked item")
        XCTAssertFalse(element("clipboard-search", app).exists, "Copying should dismiss the panel")
    }

    private func launchPanel(extraArguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-mode", "--ui-test-open-clipboard", "--ui-test-seed-clipboard",
                               "-popupPosition", "center", "-mactool.clipboard.compactCount", "40",
                               "-pasteByDefault", "NO"] + extraArguments
        app.launch()
        return app
    }

    private func element(_ identifier: String, _ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func preview(_ text: String, _ app: XCUIApplication) -> XCUIElement {
        element("clipboard-preview", app).staticTexts[text]
    }
}
