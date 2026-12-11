import AppKit
import ApplicationServices
@testable import MacTool
import XCTest

@MainActor
final class CleanHostTests: XCTestCase {
    func testEmptyHostMenuHasOnlyHostControls() {
        XCTAssertEqual(MacToolAppDelegate().buildMenu().items.map(\.title),
            ["插件管理…", "设置…", "关于 MacTool", "退出 MacTool"])
    }

    func testHostControlItemsHaveDistinctActions() {
        let items = MacToolAppDelegate().buildMenu().items
        let actions = items.compactMap { $0.action }.map { NSStringFromSelector($0) }
        XCTAssertEqual(Set(actions).count, actions.count, "宿主菜单项不应有两个入口指向同一动作")
    }

    func testManagementAndSettingsItemsDisabledWhenPlatformUnavailable() {
        // 测试宿主未装配平台：两项无页面可开应禁用，关于/退出仍可用。
        let enabledByTitle = Dictionary(
            uniqueKeysWithValues: MacToolAppDelegate().buildMenu().items.map { ($0.title, $0.isEnabled) }
        )
        XCTAssertEqual(enabledByTitle["插件管理…"], false)
        XCTAssertEqual(enabledByTitle["设置…"], false)
        XCTAssertEqual(enabledByTitle["退出 MacTool"], true)
    }

    func testClosingLastWindowDoesNotTerminateHost() {
        // 菜单栏常驻：插件管理/设置关窗不应连带退出宿主（回归：关窗即退出）。
        XCTAssertFalse(MacToolAppDelegate().applicationShouldTerminateAfterLastWindowClosed(NSApp))
    }

    func testFinderAutomationStatusMapping() {
        XCTAssertEqual(HostFinderAutomationStatus(result: noErr), .granted)
        XCTAssertEqual(
            HostFinderAutomationStatus(result: OSStatus(errAEEventWouldRequireUserConsent)),
            .notRequested
        )
        XCTAssertEqual(
            HostFinderAutomationStatus(result: OSStatus(errAEEventNotPermitted)), .denied
        )
        XCTAssertEqual(
            HostFinderAutomationStatus(result: OSStatus(procNotFound)), .finderNotRunning
        )
        XCTAssertEqual(HostFinderAutomationStatus(result: -1), .unavailable(-1))
    }

    func testSetStatusItemVisibleWithoutCreatedItemIsNoOp() {
        // 未启动实例无状态项：显隐切换应安全无操作（启动时以存储为准）。
        MacToolAppDelegate().setStatusItemVisible(false)
        MacToolAppDelegate().setStatusItemVisible(true)
    }

    func testActivationActionMapping() {
        XCTAssertEqual(HostSingleInstanceGuard.activationAction(forArguments: []), "management")
        XCTAssertEqual(HostSingleInstanceGuard.activationAction(forArguments: ["--show-settings"]), "settings")
        XCTAssertEqual(HostSingleInstanceGuard.activationAction(forArguments: ["--show-plugin-management"]), "management")
        XCTAssertEqual(
            HostSingleInstanceGuard.activationAction(forArguments: ["--show-settings", "--show-plugin-management"]),
            "management")
    }

    func testHostDoesNotConstructFeatureMenuItems() {
        let titles = MacToolAppDelegate().buildMenu().items.map(\.title)
        for title in ["最近剪贴板", "开始截图…", "图片与文件工具", "应用启动器"] {
            XCTAssertFalse(titles.contains(title))
        }
    }
}
