@testable import NativeFeatureRuntime
import XCTest

final class InputMonitorStatusTests: XCTestCase {
    func testInactiveListenerDoesNotInventAPermissionFailure() {
        let status = InputMonitorStatus(tapActive: false)
        XCTAssertEqual(status.title, "输入监听未启用")
        XCTAssertNotNil(status.footer)
        XCTAssertFalse(status.footer?.contains("即可恢复") ?? true)
        XCTAssertFalse(status.isReady)
    }

    func testActiveStateHasNoWarningFooter() {
        let status = InputMonitorStatus(tapActive: true)
        XCTAssertEqual(status.title, "输入监听已启用")
        XCTAssertNil(status.footer)
        XCTAssertTrue(status.isReady)
    }

    func testFeatureDisabledTakesPrecedenceOverPermissionAndStaleTap() {
        let status = InputMonitorStatus(tapActive: true, enabled: false, accessibility: false, creationFailed: true)
        XCTAssertEqual(status.title, "鼠标增强已关闭")
        XCTAssertEqual(status.symbol, "pause.circle")
        XCTAssertFalse(status.isReady)
    }

    func testRevokedAccessibilityTakesPrecedenceOverStaleTap() {
        let status = InputMonitorStatus(tapActive: true, accessibility: false)
        XCTAssertEqual(status.title, "输入监听等待辅助功能授权")
        XCTAssertFalse(status.isReady)
    }

    func testCreationFailureIsSeparateFromPermissionState() {
        let status = InputMonitorStatus(tapActive: false, creationFailed: true)
        XCTAssertEqual(status.title, "输入监听启用失败")
        XCTAssertFalse(status.isReady)
    }
}
