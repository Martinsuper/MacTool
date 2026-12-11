#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
import Foundation

/// Controller-owned state for a single editor image import.
///
/// The coordinator owns the task; this value owns the placement and toolbar
/// state the controller derives from it. Keeping the transition in one place
/// makes the "a rejected trigger must not disturb an in-flight import" rule
/// explicit and unit-testable without constructing an AppKit editor window.
struct EditorImageImportState {
    private(set) var isImporting = false
    private(set) var placement: EditorInsertionPlacement?
    private(set) var reducedMotion = false

    /// Starts the in-progress state only when the coordinator can accept a
    /// new import. A rejected trigger returns false and leaves every field
    /// untouched, so the first import keeps its placement and its result
    /// still commits when decoding finishes (PASI-158 duplicate-trigger fix).
    @discardableResult
    mutating func begin(
        canBegin: Bool,
        placement: EditorInsertionPlacement,
        reducedMotion: Bool
    ) -> Bool {
        guard canBegin else { return false }
        isImporting = true
        self.placement = placement
        self.reducedMotion = reducedMotion
        return true
    }

    /// Consumes the placement for the atomic canvas commit and clears the
    /// in-progress state. Returns nil when no import is active, so a late
    /// result after tearDown can never touch the canvas or the undo stack.
    mutating func consumePlacement() -> EditorInsertionPlacement? {
        defer { finish() }
        return placement
    }

    mutating func finish() {
        isImporting = false
        placement = nil
    }
}

#endif
