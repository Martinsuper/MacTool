import AppKit
import SwiftUI

extension KeyCodes {
    static func shortcut(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> String? {
        guard modifierFlags[UInt32(keyCode)] == nil,
              let key = table.first(where: { $0.value == UInt32(keyCode) })?.key else { return nil }
        var parts: [String] = []
        if flags.contains(.control) { parts.append("ctrl") }
        if flags.contains(.option) { parts.append("option") }
        if flags.contains(.command) { parts.append("cmd") }
        if flags.contains(.shift) { parts.append("shift") }
        parts.append(key)
        return parts.joined(separator: "+")
    }
}

/// Captures only while this control has focus; no global event monitor or permission.
struct ShortcutRecorder: View {
    @Binding var shortcut: String
    @State private var capturing = false

    var body: some View {
        Text(capturing ? "按下组合键…" : "重新录制")
            .font(.callout)
            .fontWeight(.medium)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(capturing ? Color.accentColor : Color.primary)
            .padding(.horizontal, 11)
            .frame(height: 28)
            .allowsHitTesting(false)
            .background {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(capturing ? Color.accentColor.opacity(0.15) : Color(nsColor: .controlColor))
                    CaptureControl(shortcut: $shortcut, capturing: $capturing)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(capturing ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }

    private struct CaptureControl: NSViewRepresentable {
        @Binding var shortcut: String
        @Binding var capturing: Bool
        func makeNSView(context: Context) -> CaptureButton {
            let button = CaptureButton()
            button.title = ""
            button.isBordered = false
            button.target = button
            button.action = #selector(CaptureButton.beginCapture)
            return button
        }

        func updateNSView(_ button: CaptureButton, context: Context) {
            button.onCapture = { shortcut = $0 }
            button.onStateChange = { capturing = $0 }
            button.setAccessibilityLabel(capturing ? "按下组合键" : "重新录制")
        }
    }

    final class CaptureButton: NSButton {
        var onCapture: ((String) -> Void)?
        var onStateChange: ((Bool) -> Void)?
        private var capturing = false
        override var acceptsFirstResponder: Bool { true }
        @objc func beginCapture() {
            if capturing {
                stopCapture(resign: true)
                return
            }
            guard let window, window.makeFirstResponder(self) else { return }
            capturing = true
            onStateChange?(true)
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil && capturing {
                stopCapture(resign: false)
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func resignFirstResponder() -> Bool {
            if capturing {
                capturing = false
                onStateChange?(false)
            }
            return super.resignFirstResponder()
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard capturing, window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
            capture(event)
            return true
        }

        override func keyDown(with event: NSEvent) {
            guard capturing else { super.keyDown(with: event); return }
            capture(event)
        }

        private func stopCapture(resign: Bool) {
            guard capturing else { return }
            capturing = false
            onStateChange?(false)
            if resign, window?.firstResponder === self {
                window?.makeFirstResponder(nil)
            }
        }

        private func capture(_ event: NSEvent) {
            if event.keyCode == 53 {
                stopCapture(resign: true)
                return
            }
            guard let value = KeyCodes.shortcut(keyCode: event.keyCode, flags: event.modifierFlags) else { return }
            onCapture?(value)
            stopCapture(resign: true)
        }
    }
}
