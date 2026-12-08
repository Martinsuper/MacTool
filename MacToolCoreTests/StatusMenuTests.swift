import AppKit
@testable import MacTool
import XCTest

@MainActor
final class StatusMenuTests: XCTestCase {
    func testMenuGroupsFrequentActionsAndToolsWithOneSettingsEntry() {
        withEnabledFeatures { features in
            let menu = MacToolAppDelegate().buildMenu(features: features)
            XCTAssertEqual(menu.items.map { $0.isSeparatorItem ? "—" : $0.title }, [
                "最近剪贴板", "开始截图…", "—", "图片与文件工具", "应用启动器", "—", "设置…", "退出 MacTool"
            ])
            let tools = menu.items.first { $0.title == "图片与文件工具" }?.submenu
            XCTAssertEqual(tools?.items.filter { !$0.isSeparatorItem }.map(\.title), [
                "截图到独立编辑器…", "编辑剪贴板图片…", "屏幕取色…", "先在 Finder 中选中图片或文件",
                "钉住所选图片…", "上传所选文件…", "上传历史…"
            ])
            XCTAssertFalse(menu.items.contains { $0.title.contains("设置") && $0.title != "设置…" })
        }
    }

    func testDisabledFeaturesLeaveSettingsAccessibleWithoutEmptyGroups() {
        withEnabledFeatures { features in
            for feature in features { feature.isEnabled = false }
            let menu = MacToolAppDelegate().buildMenu(features: features)
            XCTAssertEqual(menu.items.map(\.title), ["设置…", "退出 MacTool"])
            XCTAssertFalse(menu.items.contains(where: \.isSeparatorItem))
        }
    }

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

    private func withEnabledFeatures(_ action: ([Feature]) -> Void) {
        let previous = FeatureID.allCases.map { ($0.enabledDefaultsKey, UserDefaults.standard.object(forKey: $0.enabledDefaultsKey)) }
        defer { for (key, value) in previous { restore(value, key: key) } }
        for id in FeatureID.allCases { FeatureFlags.setEnabled(id, true) }
        action([ClipboardController(), ScreenshotController(), LauncherController()])
    }

    private func restore(_ value: Any?, key: String) {
        if let value { UserDefaults.standard.set(value, forKey: key) }
        else { UserDefaults.standard.removeObject(forKey: key) }
    }
}
