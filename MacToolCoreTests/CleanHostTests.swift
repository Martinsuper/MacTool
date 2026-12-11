import AppKit
@testable import MacTool
import XCTest

@MainActor
final class CleanHostTests: XCTestCase {
    func testEmptyHostMenuHasOnlyHostControls() {
        XCTAssertEqual(MacToolAppDelegate().buildMenu().items.map(\.title),
            ["插件管理…", "设置…", "关于 MacTool", "退出 MacTool"])
    }

    func testHostDoesNotConstructFeatureMenuItems() {
        let titles = MacToolAppDelegate().buildMenu().items.map(\.title)
        for title in ["最近剪贴板", "开始截图…", "图片与文件工具", "应用启动器"] {
            XCTAssertFalse(titles.contains(title))
        }
    }
}
