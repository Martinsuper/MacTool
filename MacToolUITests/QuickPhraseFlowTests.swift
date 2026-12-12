import AppKit
import XCTest

final class QuickPhraseFlowTests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    func testMultipleCandidatesDuplicateDraftEditAndDelete() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-mode", "--ui-test-open-settings", "-pasteByDefault", "NO", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        openPhrases(app)
        element("quick-phrase-add", app).click()
        enter(" AbC ", into: element("quick-phrase-trigger", app))
        enter("alpha", into: element("quick-phrase-candidate-0", app))
        element("quick-phrase-add-candidate", app).click()
        enter("beta", into: element("quick-phrase-candidate-1", app))
        element("quick-phrase-save", app).click()
        XCTAssertTrue(element("quick-phrase-edit-AbC", app).waitForExistence(timeout: 3))

        // A rejected duplicate stays in the editor with its candidate intact.
        element("quick-phrase-add", app).click()
        let save = element("quick-phrase-save", app)
        XCTAssertFalse(save.isEnabled)
        enter("abc", into: element("quick-phrase-trigger", app))
        XCTAssertFalse(save.isEnabled)
        enter("keep this draft", into: element("quick-phrase-candidate-0", app))
        save.click()
        XCTAssertTrue(element("quick-phrase-error", app).waitForExistence(timeout: 2))
        XCTAssertEqual(element("quick-phrase-candidate-0", app).value as? String, "keep this draft")
        app.typeKey(.escape, modifierFlags: [])

        app.activate()
        openPhrases(app)
        element("quick-phrase-edit-AbC", app).click()
        enter("updated", into: element("quick-phrase-trigger", app))
        element("quick-phrase-save", app).click()
        XCTAssertTrue(element("quick-phrase-delete-updated", app).waitForExistence(timeout: 3))
        element("quick-phrase-delete-updated", app).click()
        XCTAssertFalse(element("quick-phrase-edit-updated", app).waitForExistence(timeout: 3))
    }

    func testExactMatchingAndKeyboardCopyInRealPanel() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-mode", "--ui-test-seed-quick-phrase", "--ui-test-open-clipboard", "-pasteByDefault", "NO"]
        app.launch()
        let search = element("clipboard-search", app)
        XCTAssertTrue(search.waitForExistence(timeout: 3), app.debugDescription)
        enter("ab", into: search)
        XCTAssertFalse(element("quick-phrase-result-0", app).exists)
        enter(" ABC ", into: search)
        XCTAssertTrue(element("quick-phrase-result-0", app).waitForExistence(timeout: 3))
        XCTAssertTrue(element("quick-phrase-result-1", app).exists)
        let pasteboard = NSPasteboard.general
        let snapshot = pasteboard.pasteboardItems?.map { item in
            item.types.reduce(into: [NSPasteboard.PasteboardType: Data]()) { $0[$1] = item.data(forType: $1) }
        } ?? []
        defer {
            pasteboard.clearContents()
            let items = snapshot.map { formats in
                let item = NSPasteboardItem()
                for (type, data) in formats { item.setData(data, forType: type) }
                return item
            }
            if !items.isEmpty { pasteboard.writeObjects(items) }
        }
        search.typeKey(.downArrow, modifierFlags: [])
        search.typeKey(.downArrow, modifierFlags: [])
        search.typeKey(.return, modifierFlags: [])
        let copied = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in pasteboard.string(forType: .string) == "beta" }, object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [copied], timeout: 3), .completed)
    }

    private func openPhrases(_ app: XCUIApplication) {
        let sidebar = element("settings-sidebar-clipboardGeneral", app)
        XCTAssertTrue(sidebar.waitForExistence(timeout: 5))
        sidebar.click()
        element("settings-tab-clipboardQuickPhrases", app).click()
        XCTAssertTrue(element("quick-phrase-add", app).waitForExistence(timeout: 3))
    }

    private func enter(_ text: String, into field: XCUIElement) {
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        UITestTextInput.paste(text, into: field)
    }

    private func element(_ identifier: String, _ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }
}
