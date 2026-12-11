import AppKit
@testable import NativeFeatureRuntime
import XCTest

@MainActor
final class InputScrollTests: XCTestCase {
    func testReverseWithoutSmoothingReversesEveryVerticalDelta() throws {
        let controller = ScrollController()
        controller.settings.configuration.wheel.smooth = false
        controller.settings.configuration.wheel.reverse = true

        for amount: Int32 in [1, -1, 3, -3] {
            let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line,
                                             wheelCount: 2, wheel1: amount, wheel2: 2, wheel3: 0))
            let vertical: [CGEventField] = [.scrollWheelEventDeltaAxis1,
                                            .scrollWheelEventFixedPtDeltaAxis1,
                                            .scrollWheelEventPointDeltaAxis1]
            let horizontal: [CGEventField] = [.scrollWheelEventDeltaAxis2,
                                              .scrollWheelEventFixedPtDeltaAxis2,
                                              .scrollWheelEventPointDeltaAxis2]
            let originalVertical = vertical.map { event.getIntegerValueField($0) }
            let originalHorizontal = horizontal.map { event.getIntegerValueField($0) }

            XCTAssertFalse(controller.scroll(event), "The modified original event must still be delivered")
            XCTAssertEqual(vertical.map { event.getIntegerValueField($0) }, originalVertical.map { -$0 })
            XCTAssertEqual(horizontal.map { event.getIntegerValueField($0) }, originalHorizontal)
        }
    }

    func testContinuousScrollingKeepsSystemDirection() throws {
        let controller = ScrollController()
        controller.settings.configuration.wheel.smooth = false
        controller.settings.configuration.wheel.reverse = true
        let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                         wheelCount: 1, wheel1: 20, wheel2: 0, wheel3: 0))
        let original = try XCTUnwrap(event.data)

        XCTAssertFalse(controller.scroll(event))
        XCTAssertEqual(event.data, original)
    }
}
