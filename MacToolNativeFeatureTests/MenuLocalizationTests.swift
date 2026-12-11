import AppKit
@testable import NativeFeatureRuntime
import XCTest

@MainActor
final class MenuLocalizationTests: XCTestCase {
    /// 标题经 String Catalog 本地化：解析结果应为中文源串或英文译文之一，
    /// 且绝不把原始 key 泄漏为 UI 文案（与运行机器语言环境无关）。
    func testSettingsPaneTitlesAndSidebarTitlesAreLocalized() {
        let groupTitles: [SettingsPaneID.Group: (zh: String, en: String)] = [
            .clipboard: ("剪贴板", "Clipboard"),
            .input: ("鼠标与滚动", "Mouse & Scrolling"),
            .quickAccess: ("快速启动", "Quick Launch"),
            .general: ("通用", "General")
        ]
        for group in SettingsPaneID.Group.allCases {
            let expected = groupTitles[group]
            XCTAssertTrue(
                [expected?.zh, expected?.en].contains(group.title),
                "Group \(group.rawValue) title should be a localized string: \(group.title)"
            )
        }

        let paneTitles: [SettingsPaneID: (zh: String, en: String)] = [
            .appGeneral: ("概览", "Overview"),
            .permissions: ("权限与系统", "Permissions & System"),
            .clipboardGeneral: ("使用与快捷键", "Usage & Shortcuts"),
            .clipboardStorage: ("存储", "Storage"),
            .clipboardRules: ("规则", "Rules"),
            .clipboardPins: ("固定项", "Pinned"),
            .clipboardQuickPhrases: ("快捷短语", "Quick Phrases"),
            .clipboardAppearance: ("外观", "Appearance"),
            .input: ("滚动", "Scrolling"),
            .buttons: ("鼠标按键", "Mouse Buttons"),
            .launcher: ("应用列表", "App List"),
            .launcherShortcuts: ("启动与快捷键", "Launch & Shortcuts"),
            .screenshotGeneral: ("截图", "Screenshot"),
            .about: ("关于", "About")
        ]
        for pane in SettingsPaneID.allCases {
            let expected = paneTitles[pane]
            XCTAssertTrue(
                [expected?.zh, expected?.en].contains(pane.title),
                "Pane \(pane.rawValue) title should be a localized string: \(pane.title)"
            )

            let sidebarExpected: (zh: String, en: String)? = switch pane {
            case .clipboardGeneral: ("剪贴板", "Clipboard")
            case .input: ("鼠标与滚动", "Mouse & Scrolling")
            case .launcher: ("启动器", "Launcher")
            default: expected
            }
            XCTAssertTrue(
                [sidebarExpected?.zh, sidebarExpected?.en].contains(pane.sidebarTitle),
                "Pane \(pane.rawValue) sidebarTitle should be a localized string: \(pane.sidebarTitle)"
            )
        }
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
}
