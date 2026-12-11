import AppKit
@testable import NativeFeatureRuntime
import XCTest

@MainActor
final class StatusMenuTests: XCTestCase {
    func testLauncherEmptyStateHasAWorkingManagementEntry() {
        let launcher = LauncherController()
        let submenu = launcher.menuActions().first?.submenu
        XCTAssertEqual(submenu?.items.first?.title, "尚未添加应用")
        XCTAssertEqual(submenu?.items.first?.isEnabled, false)
        XCTAssertEqual(submenu?.items.last?.title, "管理应用…")
        XCTAssertTrue(submenu?.items.last?.target === launcher)
        XCTAssertNotNil(submenu?.items.last?.action)
    }

    func testChangedAndRemovedShortcutAppearInFreshMenu() throws {
        let defaults = UserDefaults.standard
        let key = "mactool.hotkey.popup"
        let previous = defaults.object(forKey: key)
        defer { restore(previous, key: key) }
        let custom = Hotkey(key: 49, modifiers: [.control, .option])
        defaults.set(try JSONEncoder().encode(custom), forKey: key)
        let item = ClipboardController().menuActions()[0]
        XCTAssertEqual(item.keyEquivalent, " ")
        XCTAssertEqual(item.keyEquivalentModifierMask, [.control, .option])
        defaults.set(false, forKey: key)
        let disabled = ClipboardController().menuActions()[0]
        XCTAssertEqual(disabled.keyEquivalent, "")
        XCTAssertEqual(disabled.keyEquivalentModifierMask, [])
    }

    func testMenuShortcutCharactersAndModifierFlags() {
        XCTAssertEqual(Hotkey(key: 8, modifiers: [.command, .shift]).menuKeyEquivalent, "c")
        XCTAssertEqual(Hotkey(key: 96, modifiers: []).menuKeyEquivalent, String(UnicodeScalar(NSF5FunctionKey)!))
        XCTAssertEqual(Hotkey(key: 125, modifiers: .control).menuKeyEquivalent, String(UnicodeScalar(NSDownArrowFunctionKey)!))
        XCTAssertEqual(Hotkey(key: 1, modifiers: [.command, .shift, .option, .control]).menuModifierFlags,
                       [.command, .shift, .option, .control])
        XCTAssertEqual(Hotkey(key: 49, modifiers: .option).label, "⌥空格")
    }

    func testClipboardImageAvailabilityDoesNotReadTheUserClipboard() {
        let board = NSPasteboard(name: .init("MacTool.StatusMenuTests.\(UUID())"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("ordinary text", forType: .string)
        XCTAssertFalse(ScreenshotController.hasClipboardImage(in: board))
        let image = NSImage(size: NSSize(width: 2, height: 2), flipped: false) { rect in
            NSColor.systemTeal.setFill()
            rect.fill()
            return true
        }
        board.clearContents()
        XCTAssertTrue(board.writeObjects([image]))
        XCTAssertTrue(ScreenshotController.hasClipboardImage(in: board))
    }

    private func restore(_ value: Any?, key: String) {
        if let value { UserDefaults.standard.set(value, forKey: key) }
        else { UserDefaults.standard.removeObject(forKey: key) }
    }
}
