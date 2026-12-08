import AppKit
@testable import MacTool
import XCTest

@MainActor
final class MenuLocalizationTests: XCTestCase {
    func testSettingsPaneTitlesAndSidebarTitlesAreChinese() {
        for group in SettingsPaneID.Group.allCases {
            XCTAssertTrue(
                containsChinese(group.title),
                "Group \(group.rawValue) title should contain Chinese: \(group.title)"
            )
        }

        for pane in SettingsPaneID.allCases {
            XCTAssertTrue(
                containsChinese(pane.title),
                "Pane \(pane.rawValue) title should contain Chinese: \(pane.title)"
            )
            XCTAssertTrue(
                containsChinese(pane.sidebarTitle),
                "Pane \(pane.rawValue) sidebarTitle should contain Chinese: \(pane.sidebarTitle)"
            )
        }

        XCTAssertEqual(SettingsPaneID.about.title, "关于")
        XCTAssertEqual(SettingsPaneID.screenshotGeneral.title, "截图")
        XCTAssertEqual(SettingsPaneID.clipboardStorage.title, "存储")
        XCTAssertEqual(SettingsPaneID.clipboardRules.title, "规则")
        XCTAssertEqual(SettingsPaneID.clipboardPins.title, "固定项")
        XCTAssertEqual(SettingsPaneID.clipboardQuickPhrases.title, "快捷短语")
        XCTAssertEqual(SettingsPaneID.clipboardAppearance.title, "外观")
        XCTAssertEqual(SettingsPaneID.input.title, "滚动")
        XCTAssertEqual(SettingsPaneID.buttons.title, "鼠标按键")
        XCTAssertEqual(SettingsPaneID.launcher.title, "应用列表")
        XCTAssertEqual(SettingsPaneID.launcherShortcuts.title, "启动与快捷键")
    }

    func testStatusBarMenuItemsUseChineseTitles() {
        let delegate = MacToolAppDelegate()
        let menu = delegate.buildMenu()
        let titles = menu.items.map(\.title)

        XCTAssertFalse(titles.contains("功能设置"), "Settings should have one top-level entry")
        XCTAssertTrue(titles.contains("设置…"))
        XCTAssertTrue(titles.contains("退出 MacTool"))

        XCTAssertFalse(titles.contains("Feature Settings"))
        XCTAssertFalse(titles.contains("Settings…"))
        XCTAssertFalse(titles.contains("Quit MacTool"))
    }

    func testClassicScreenshotDefaultsToChineseMenus() {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "appLanguage")
        defaults.removeObject(forKey: "appLanguage")
        defer {
            if let previous {
                defaults.set(previous, forKey: "appLanguage")
            } else {
                defaults.removeObject(forKey: "appLanguage")
            }
        }

        XCTAssertEqual(SCDefaults.language, .zh)
        XCTAssertEqual(L10n.scrollCaptureAutoScroll, "自动滚动")
        XCTAssertEqual(L10n.scrollCaptureManualScroll, "手动滚动")
        XCTAssertEqual(L10n.insertImageFromClipboard, "从剪贴板插入")
        XCTAssertEqual(L10n.insertImageFromFile, "从本地文件插入")
        XCTAssertEqual(L10n.textFontSystemDefault, "系统默认")
    }

    private func containsChinese(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
        }
    }
}
