import AppKit
@testable import NativeFeatureRuntime
import XCTest

@MainActor
final class WheelDeliveryTests: XCTestCase {
    func testFramesFollowPointerDuringSmoothingTail() throws {
        var now = 100.0
        var pointer = CGPoint(x: 100, y: 200)
        var events: [CGEvent] = []
        let delivery = WheelDelivery(now: { now }, currentLocation: { pointer }, postEvent: { events.append($0) })
        defer { delivery.cancel() }

        delivery.enqueue(x: 0, y: 100, duration: 0.4, flags: .maskShift, target: 42)
        pointer = CGPoint(x: 350, y: 250)
        now += 0.1
        delivery.deliverFrame()
        XCTAssertEqual(try XCTUnwrap(events.last).location, pointer)

        // No new wheel input: the smoothing tail must still follow the pointer,
        // including a display to the left of the main display.
        pointer = CGPoint(x: -250, y: 400)
        now += 0.1
        delivery.deliverFrame()
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(try XCTUnwrap(events.last).location, pointer)
        XCTAssertTrue(events.allSatisfy { $0.type == .scrollWheel && $0.flags == .maskShift })
    }

    func testMovingPointerPreservesBothScrollAxesAndStopsAtEnd() {
        var now = 100.0
        var pointer = CGPoint(x: 100, y: 200)
        var events: [CGEvent] = []
        let delivery = WheelDelivery(now: { now }, currentLocation: { pointer }, postEvent: { events.append($0) })
        defer { delivery.cancel() }
        delivery.enqueue(x: -80, y: 120, duration: 0.4, flags: [], target: 42)

        for frame in 1...5 {
            now = 100 + Double(frame) * 0.1
            pointer.x += 20
            delivery.deliverFrame()
        }
        XCTAssertEqual(events.reduce(Int64(0)) { $0 + $1.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) }, -80)
        XCTAssertEqual(events.reduce(Int64(0)) { $0 + $1.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) }, 120)
        let count = events.count
        now += 1
        delivery.deliverFrame()
        XCTAssertEqual(events.count, count)
    }
}
