#if MACTOOL_FEATURE_CLIPBOARD || MACTOOL_UI_TEST_HOST
import AppKit
import SwiftUI

final class ClipboardHistoryPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

struct ClipboardPanelRoot: View {
    let controller: ClipboardController

    var body: some View {
        ClipboardPanelView(controller: controller).id(controller.presentationID)
    }
}

struct ClipboardEntryPreview: View {
    let controller: ClipboardController
    let entry: ClipEntry
    @State private var content: ClipPreview?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
                switch content {
                case let .image(image):
                    Image(nsImage: image).resizable().scaledToFit()
                        .accessibilityLabel(entry.title)
                case let .text(text):
                    ScrollView {
                        Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                case nil:
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .accessibilityIdentifier("clipboard-preview-content")
            Button("复制") { controller.copy(entry, shouldPaste: false) }
        }
        // Decode a payload once per previewed entry, rather than on every list update.
        .task(id: entry.id) { content = controller.preview(entry) }
    }
}

/// AppKit updates tracking areas when a list scrolls under a stationary pointer.
/// Rechecking visibleRect also prevents clipped rows from taking the hover.
struct ClipboardRowHover: NSViewRepresentable {
    let onHover: (Bool) -> Void

    func makeNSView(context: Context) -> TrackingView { TrackingView() }

    func updateNSView(_ view: TrackingView, context: Context) {
        view.onHover = onHover
    }

    final class TrackingView: NSView {
        var onHover: ((Bool) -> Void)?
        private var hovering = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            for area in trackingAreas { removeTrackingArea(area) }
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                           owner: self, userInfo: nil))
            // Do not mutate SwiftUI state during its layout pass.
            DispatchQueue.main.async { [weak self] in self?.refreshHover() }
        }

        override func mouseEntered(with event: NSEvent) { refreshHover() }
        override func mouseExited(with event: NSEvent) { setHover(false) }

        private func refreshHover() {
            guard let window, window.isKeyWindow else { setHover(false); return }
            let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            setHover(!visibleRect.isEmpty && visibleRect.contains(point))
        }

        private func setHover(_ value: Bool) {
            guard value != hovering else { return }
            hovering = value
            onHover?(value)
        }
    }
}

#endif
