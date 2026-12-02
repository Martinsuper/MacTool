import AppKit
import XCTest

enum UITestTextInput {
    /// Paste literal fixtures through the real field editor. Simulated Latin
    /// keystrokes can otherwise become uncommitted Chinese IME candidates and
    /// block the next button click. Preserve the user's pasteboard contents.
    static func paste(_ text: String, into field: XCUIElement) {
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
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        waitForInputSourceIndicator()
        field.click()
        waitForInputSourceIndicator(stable: true)
        field.typeKey("a", modifierFlags: .command)
        field.typeKey("v", modifierFlags: .command)
        waitForInputSourceIndicator()
    }

    private static func waitForInputSourceIndicator(stable: Bool = false) {
        let indicator = XCUIApplication().buttons["InputSource"]
        var absentSince: Date?
        let absent = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            if indicator.exists { absentSince = nil; return false }
            guard stable else { return true }
            if absentSince == nil { absentSince = Date() }
            return Date().timeIntervalSince(absentSince ?? Date()) >= 1
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [absent], timeout: 6), .completed,
                       "The transient macOS input-source indicator must disappear before the next event")
    }
}
