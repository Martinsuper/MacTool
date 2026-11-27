@testable import MacTool
import XCTest

/// 输入监听状态文案必须与 `ScrollController.tapActive` 一一对应，
/// 否则设置页会显示与实际 tap 状态不符的说明。
final class InputMonitorStatusTests: XCTestCase {
    func testDisabledStateExplainsSystemDisabledMonitoring() {
        let status = InputMonitorStatus(tapActive: false)

        XCTAssertEqual(status.title, "输入监听已被系统禁用")
        XCTAssertNotNil(status.footer, "禁用状态需要说明原因与恢复方式")
        XCTAssertEqual(status.symbol, "exclamationmark.triangle.fill")
    }

    func testActiveStateHasNoWarningFooter() {
        let status = InputMonitorStatus(tapActive: true)

        XCTAssertEqual(status.title, "输入监听已启用")
        XCTAssertNil(status.footer, "启用状态不应显示故障说明")
        XCTAssertEqual(status.symbol, "checkmark.circle.fill")
    }
}
