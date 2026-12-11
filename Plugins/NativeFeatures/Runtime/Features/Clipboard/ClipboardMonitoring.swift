#if MACTOOL_FEATURE_CLIPBOARD || MACTOOL_UI_TEST_HOST
import Foundation

/// Adaptive policy for polling `NSPasteboard.changeCount`.
///
/// The pasteboard has no change notification, so the monitor polls. A fixed
/// half-second timer adds ~250 ms average latency and wakes the CPU at a steady
/// rate. This policy polls quickly while the user is copying, keeps a short
/// burst after each hit so consecutive copies are picked up without waiting a
/// full cycle, and falls back to the old cadence after a long idle period.
struct ClipboardPollPolicy {
    /// Cadence while the user is actively copying.
    var activeInterval: TimeInterval = 0.15
    /// Cadence for a short window after a detected change.
    var burstInterval: TimeInterval = 0.1
    /// Cadence after `idleThreshold` seconds without a change; equal to the
    /// legacy fixed interval so a first copy after a long pause is not slower.
    var idleInterval: TimeInterval = 0.5
    var burstDuration: TimeInterval = 1.5
    /// After ten seconds without a change the monitor returns to the legacy
    /// half-second cadence, so an idle MacTool costs the same as before.
    var idleThreshold: TimeInterval = 10

    private(set) var lastActivity: TimeInterval

    init(now: TimeInterval = 0) {
        lastActivity = now - 1_000
    }

    mutating func noteChange(at time: TimeInterval) {
        lastActivity = time
    }

    /// Short burst window follows every detected change, including changes the
    /// monitor recorded itself (e.g. copy from the panel).
    func isBursting(at time: TimeInterval) -> Bool {
        time - lastActivity < burstDuration
    }

    func interval(at time: TimeInterval) -> TimeInterval {
        if time - lastActivity < burstDuration { return burstInterval }
        if time - lastActivity >= idleThreshold { return idleInterval }
        return activeInterval
    }

    /// Time to wait before the next poll, never less than a millisecond.
    func delay(at time: TimeInterval) -> TimeInterval {
        max(0.001, interval(at: time))
    }
}

/// Pure helpers behind the batch / sequential paste actions so the ordering and
/// joining rules can be tested without a pasteboard.
enum ClipboardPastePlanner {
    /// Entries in the order the panel shows them, de-duplicated, text first as
    /// required by their position in the list.
    static func orderedSelection(_ ids: Set<String>, entries: [ClipEntry]) -> [ClipEntry] {
        entries.filter { ids.contains($0.id) }
    }

    /// Joins the text of the given entries into one pasteboard payload.
    static func batchText(_ texts: [String], separator: String = "\n") -> String {
        texts.map { $0.trimmingCharacters(in: .newlines) }
            .filter { !$0.isEmpty }
            .joined(separator: separator)
    }
}

#endif
