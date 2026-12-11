import Foundation
@testable import NativeFeatureRuntime
import XCTest

/// L1 of PASI-127: archive a before/after comparison for a *truly idle*
/// pasteboard (no copy events at all). The M1 sparse-copy benchmark showed a
/// wakeup increase (260 -> 469 / 130 s) because of the short burst after each
/// copy; that scenario is intentionally different from the one measured here.
///
/// Run `Scripts/benchmark-idle-energy.sh` to produce
/// `docs/performance/m1-idle-energy.json`.
final class ClipboardIdleEnergyTests: XCTestCase {
    private static let horizon: TimeInterval = 130
    private static let legacyInterval: TimeInterval = 0.5

    /// A policy that has never seen a change starts in the legacy cadence, so
    /// a machine on which nothing is copied costs exactly what it did before.
    func testTrulyIdleWakeupsMatchLegacyCadence() {
        let legacy = wakeups(interval: Self.legacyInterval, horizon: Self.horizon)
        var policy = ClipboardPollPolicy(now: 0)
        let adaptive = wakeups(policy: &policy, horizon: Self.horizon)

        report("legacy_wakeups", "\(legacy)")
        report("adaptive_wakeups", "\(adaptive)")
        report("wakeup_delta", "\(adaptive - legacy)")

        XCTAssertEqual(adaptive, legacy, "With no copy events the idle cadence must match the legacy timer")
        XCTAssertEqual(policy.interval(at: Self.horizon), Self.legacyInterval)
    }

    /// After the last copy the monitor keeps a 1.5 s burst and a 10 s active
    /// window, then settles back to the legacy cadence. Quantify the tail so
    /// the archived conclusion does not hide it.
    func testIdleSettlesAfterLastCopy() {
        var policy = ClipboardPollPolicy(now: 0)
        policy.noteChange(at: 0)
        var tick: TimeInterval = 0
        var wakeupsAfterLastCopy = 0
        while tick < Self.horizon {
            tick += policy.delay(at: tick)
            wakeupsAfterLastCopy += 1
        }

        report("settle_last_copy_wakeups", "\(wakeupsAfterLastCopy)")
        report("settle_legacy_window_wakeups", "\(Int(10 / Self.legacyInterval))")
        report("settle_interval_after_10s", "\(policy.interval(at: 10.5))")

        XCTAssertEqual(policy.interval(at: 10.5), Self.legacyInterval)
        XCTAssertGreaterThan(wakeupsAfterLastCopy, Int(Self.horizon / Self.legacyInterval))
    }

    /// One idle wake still only reads `changeCount`; the main-thread saving
    /// comes from removing the per-copy full reload (measured separately).
    @MainActor
    func testIdlePollMainThreadCost() {
        let reads = 2_000
        let start = ProcessInfo.processInfo.systemUptime
        var checksum = 0
        for _ in 0..<reads { checksum &+= NSPasteboard.general.changeCount }
        let perRead = (ProcessInfo.processInfo.systemUptime - start) / Double(reads) * 1_000_000

        report("poll_read_us", String(format: "%.2f", perRead))
        report("idle_cpu_us_per_second", String(format: "%.2f", perRead / Self.legacyInterval))
        report("poll_checksum", "\(checksum)")

        XCTAssertLessThan(perRead, 1_000)
    }

    private func wakeups(interval: TimeInterval, horizon: TimeInterval) -> Int {
        var tick: TimeInterval = 0
        var count = 0
        while tick < horizon {
            tick += interval
            count += 1
        }
        return count
    }

    private func wakeups(policy: inout ClipboardPollPolicy, horizon: TimeInterval) -> Int {
        var tick: TimeInterval = 0
        var count = 0
        while tick < horizon {
            tick += policy.delay(at: tick)
            count += 1
        }
        return count
    }

    private func report(_ name: String, _ value: String) {
        print("IDLE_ENERGY \(name)=\(value)")
    }
}
