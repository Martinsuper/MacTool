#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
import AppKit
import Foundation
import UniformTypeIdentifiers

/// Captured synchronously on the main actor at the moment the user triggers
/// insertion. The background pipeline consumes only this value and must never
/// touch `NSPasteboard.general` again.
struct ClipboardImageSnapshot: Sendable {
    let source: ImageImportSource
    let displayName: String?
    let changeCount: Int
    let typeIdentifier: String
    let byteCount: Int

    /// Must be called on the main thread, at the instant the user triggers
    /// insertion. Mirrors the project's existing pasteboard access convention.
    static func capture() -> ClipboardImageSnapshot? {
        let startedAt = Date()
        let pasteboard = NSPasteboard.general
        let changeCount = pasteboard.changeCount

        // A single copied image file wins over its icon representation; this
        // preserves the existing priority in ClipboardImageSource.currentImage.
        let urls = ClipboardImageSource.currentImageFileURLs()
        if urls.count == 1 {
            let url = urls[0]
            let snapshot = ClipboardImageSnapshot(
                source: .fileURL(url),
                displayName: url.lastPathComponent,
                changeCount: changeCount,
                typeIdentifier: "file",
                byteCount: 0
            )
            record(changeCount: changeCount, type: "file", bytes: 0, startedAt: startedAt)
            return snapshot
        }
        guard urls.isEmpty else {
            // Multiple image files remain ambiguous, matching current behavior.
            record(changeCount: changeCount, type: "none", bytes: 0, startedAt: startedAt)
            return nil
        }

        for candidate in clipboardTypes {
            guard let data = pasteboard.data(forType: candidate.pasteboardType) else { continue }
            let snapshot = ClipboardImageSnapshot(
                source: .clipboardData(data, contentType: candidate.utType),
                displayName: nil,
                changeCount: changeCount,
                typeIdentifier: candidate.utType.identifier,
                byteCount: data.count
            )
            record(
                changeCount: changeCount,
                type: candidate.utType.identifier,
                bytes: data.count,
                startedAt: startedAt
            )
            return snapshot
        }

        record(changeCount: changeCount, type: "none", bytes: 0, startedAt: startedAt)
        return nil
    }

    private static let clipboardTypes: [(pasteboardType: NSPasteboard.PasteboardType, utType: UTType)] = [
        (.png, .png),
        (.tiff, .tiff),
        (NSPasteboard.PasteboardType(UTType.jpeg.identifier), .jpeg),
        (NSPasteboard.PasteboardType(UTType.heic.identifier), .heic),
        (NSPasteboard.PasteboardType("public.heif"), UTType("public.heif") ?? .heic),
        (NSPasteboard.PasteboardType("org.webmproject.webp"), UTType("org.webmproject.webp") ?? .png)
    ]

    private static func record(changeCount: Int, type: String, bytes: Int, startedAt: Date) {
        PhotoImportInstrumentation.shared.record(
            "clipboard_snapshot",
            fields: [
                "changeCount": String(changeCount),
                "type": type,
                "bytes": String(bytes),
                "durationMs": String(Int(Date().timeIntervalSince(startedAt) * 1000))
            ]
        )
    }
}

#endif
