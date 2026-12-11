import Foundation
@testable import NativeFeatureRuntime
import XCTest

/// 单实例判定逻辑的确定性测试。真正的激活/退出是 AppKit 副作用，不在单测范围。
final class SingleInstanceTests: XCTestCase {
    private let bundleID = "com.mactool.MacTool"
    private let ownPID: pid_t = 100

    private func instance(
        _ pid: pid_t,
        bundle: String? = nil,
        launched: Date? = nil
    ) -> SingleInstanceDetector.RunningInstance {
        SingleInstanceDetector.RunningInstance(
            bundleIdentifier: bundle ?? bundleID,
            processIdentifier: pid,
            launchedAt: launched
        )
    }

    func testIgnoresOwnProcess() {
        let existing = SingleInstanceDetector.existingInstance(
            bundleIdentifier: bundleID,
            ownPID: ownPID,
            running: [instance(ownPID)]
        )

        XCTAssertNil(existing)
    }

    func testDetectsOtherInstanceOfSameBundle() {
        let existing = SingleInstanceDetector.existingInstance(
            bundleIdentifier: bundleID,
            ownPID: ownPID,
            running: [instance(ownPID), instance(200)]
        )

        XCTAssertEqual(existing?.processIdentifier, 200)
    }

    func testIgnoresOtherBundleIdentifiers() {
        let existing = SingleInstanceDetector.existingInstance(
            bundleIdentifier: bundleID,
            ownPID: ownPID,
            running: [
                instance(201, bundle: "com.mactool.MacToolUITests"),
                instance(202, bundle: "com.apple.Safari"),
                SingleInstanceDetector.RunningInstance(
                    bundleIdentifier: nil, processIdentifier: 203, launchedAt: nil
                )
            ]
        )

        XCTAssertNil(existing)
    }

    func testPrefersEarliestLaunchedInstance() {
        let early = Date(timeIntervalSince1970: 1_000)
        let late = Date(timeIntervalSince1970: 2_000)
        let existing = SingleInstanceDetector.existingInstance(
            bundleIdentifier: bundleID,
            ownPID: ownPID,
            running: [instance(301, launched: late), instance(302, launched: early)]
        )

        XCTAssertEqual(existing?.processIdentifier, 302, "激活最早启动的实例，避免两个新实例互相退出")
    }

    func testUnknownLaunchDatesSortLast() {
        let known = Date(timeIntervalSince1970: 3_000)
        let existing = SingleInstanceDetector.existingInstance(
            bundleIdentifier: bundleID,
            ownPID: ownPID,
            running: [instance(401, launched: nil), instance(402, launched: known)]
        )

        XCTAssertEqual(existing?.processIdentifier, 402)
    }
}
