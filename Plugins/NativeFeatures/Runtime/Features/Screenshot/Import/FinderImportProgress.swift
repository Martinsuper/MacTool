#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
import AppKit

@MainActor
protocol FinderImportProgressPresenting {
    func update(completed: Int, total: Int?, cancel: @escaping () -> Void)
    func dismiss()
}

/// A nonactivating panel keeps the batch visible without taking focus from
/// Finder or the editor. Cancel preserves pins that have already opened.
@MainActor
final class FinderImportProgressPanel: NSObject, FinderImportProgressPresenting {
    private var panel: NSPanel?
    private var label: NSTextField?
    private var indicator: NSProgressIndicator?
    private var cancelAction: (() -> Void)?

    func update(completed: Int, total: Int?, cancel: @escaping () -> Void) {
        if panel == nil { makePanel() }
        cancelAction = cancel
        label?.stringValue = total.map { String(format: L10n.pinBatchProgress, completed, $0) }
            ?? L10n.imageImportInProgressShort
        indicator?.isIndeterminate = total == nil
        if let total {
            indicator?.stopAnimation(nil)
            indicator?.maxValue = Double(total)
            indicator?.doubleValue = Double(completed)
        } else {
            indicator?.startAnimation(nil)
        }
        panel?.orderFrontRegardless()
    }

    func dismiss() {
        panel?.orderOut(nil)
        panel = nil
        label = nil
        indicator = nil
        cancelAction = nil
    }

    @objc private func cancelImport() { cancelAction?() }

    private func makePanel() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 116),
            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.title = L10n.pinBatchTitle
        panel.setAccessibilityIdentifier("finder-import-progress-window")
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let label = NSTextField(labelWithString: "")
        label.frame = NSRect(x: 20, y: 76, width: 320, height: 20)
        label.setAccessibilityIdentifier("finder-import-progress-label")
        let indicator = NSProgressIndicator(frame: NSRect(x: 20, y: 48, width: 320, height: 16))
        indicator.style = .bar
        indicator.setAccessibilityIdentifier("finder-import-progress")
        let cancel = NSButton(title: L10n.pinBatchCancel, target: self, action: #selector(cancelImport))
        cancel.frame = NSRect(x: 252, y: 10, width: 88, height: 28)
        cancel.bezelStyle = .rounded
        cancel.setAccessibilityIdentifier("finder-import-cancel")
        for view in [label, indicator, cancel] { panel.contentView?.addSubview(view) }
        if let frame = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: frame.maxX - panel.frame.width - 20, y: frame.minY + 20))
        } else {
            panel.center()
        }
        self.panel = panel
        self.label = label
        self.indicator = indicator
    }
}

#endif
