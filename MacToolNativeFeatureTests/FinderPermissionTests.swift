import ApplicationServices
@testable import NativeFeatureRuntime
import XCTest

final class FinderPermissionTests: XCTestCase {
    func testFinderPermissionResultsRemainDistinct() {
        XCTAssertEqual(FinderAutomationStatus(result: noErr), .granted)
        XCTAssertEqual(FinderAutomationStatus(result: OSStatus(errAEEventWouldRequireUserConsent)), .notRequested)
        XCTAssertEqual(FinderAutomationStatus(result: OSStatus(errAEEventNotPermitted)), .denied)
        XCTAssertEqual(FinderAutomationStatus(result: OSStatus(procNotFound)), .finderNotRunning)
        XCTAssertEqual(FinderAutomationStatus(result: -50), .unavailable(-50))
    }

    func testAppleScriptDenialGivesPermissionRecoveryInstructions() {
        let error = FinderSelectionError(code: -1743)
        XCTAssertEqual(error, .permissionDenied)
        XCTAssertTrue(error.localizedDescription.contains("权限与系统"))
        XCTAssertFalse(error.localizedDescription.contains("没有可用"))
    }

    func testScriptFailureIsNotReportedAsPermissionDenial() {
        XCTAssertEqual(FinderSelectionError(code: -600), .executionFailed(-600))
        XCTAssertTrue(FinderSelectionError(code: -600).localizedDescription.contains("-600"))
    }
}
