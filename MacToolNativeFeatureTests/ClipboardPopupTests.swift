import AppKit
@testable import NativeFeatureRuntime
import XCTest

@MainActor
final class ClipboardPopupTests: XCTestCase {
    private final class Panel: NSPanel {
        var fixtureVisible = true
        var key = false
        var activeSpace = true
        var opens = 0
        var closes = 0

        override var isVisible: Bool { fixtureVisible }
        override var isKeyWindow: Bool { key }
        override var isOnActiveSpace: Bool { activeSpace }
        override func makeKeyAndOrderFront(_ sender: Any?) { opens += 1 }
        override func close() { closes += 1 }
    }

    func testVisibleUnfocusedPanelIsPresentedOnFirstInvocation() throws {
        try withController { controller, panel in
            let previous = controller.presentationID
            controller.fullHistory = true
            controller.updateSearch("missing")
            controller.togglePopup()
            XCTAssertEqual(panel.opens, 1)
            XCTAssertEqual(panel.closes, 0)
            XCTAssertFalse(controller.fullHistory)
            XCTAssertNil(controller.searchResults)
            XCTAssertNotEqual(previous, controller.presentationID, "Reopening must reset stale UI state")
        }
    }

    func testFocusedPanelOnCurrentSpaceTogglesClosed() throws {
        try withController { controller, panel in
            panel.key = true
            controller.togglePopup()
            XCTAssertEqual(panel.opens, 0)
            XCTAssertEqual(panel.closes, 1)
        }
    }

    func testResignKeyClosesVisiblePanel() throws {
        try withController { controller, panel in
            panel.key = true
            controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: panel))
            XCTAssertEqual(panel.closes, 1)
        }
    }

    func testPanelOnAnotherSpaceIsPresentedInsteadOfClosed() throws {
        try withController { controller, panel in
            panel.key = true
            panel.activeSpace = false
            controller.togglePopup()
            XCTAssertEqual(panel.opens, 1)
            XCTAssertEqual(panel.closes, 0)
        }
    }

    private func withController(_ action: (ClipboardController, Panel) -> Void) throws {
        let key = FeatureID.clipboard.enabledDefaultsKey
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        FeatureFlags.setEnabled(.clipboard, true)
        let controller = ClipboardController()
        controller.library = try ClipboardLibrary(persistent: false)
        let panel = Panel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        controller.panel = panel
        action(controller, panel)
    }
}
