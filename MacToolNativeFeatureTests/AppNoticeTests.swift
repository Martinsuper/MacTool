import AppKit
@testable import NativeFeatureRuntime
import XCTest

/// 非阻塞提示（HUD）渠道的核心契约：能显示、不抢焦点、可自行隐藏。
/// 这是替代 `NSAlert.runModal()` 的那条路径，验证它不会把主流程卡住或顶到前台。
@MainActor
final class AppNoticeTests: XCTestCase {
    override func tearDown() async throws {
        AppNoticeCenter.shared.dismiss()
        try await Task.sleep(for: .milliseconds(300))
    }

    func testNoticeAppearsWithoutActivatingApplication() async {
        let wasActive = NSApp.isActive

        AppNoticeCenter.shared.show("无法打开 Safari：请确认应用仍在原位置。", kind: .error, duration: .seconds(30))

        XCTAssertTrue(AppNoticeCenter.shared.isPresenting, "提示应立即可见")
        XCTAssertEqual(NSApp.isActive, wasActive, "非阻塞提示不应激活应用或抢走焦点")

        AppNoticeCenter.shared.dismiss()
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(AppNoticeCenter.shared.isPresenting, "提示应能自行隐藏，不遗留悬浮窗")
    }
}
