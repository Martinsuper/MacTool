#if MACTOOL_FEATURE_CLIPBOARD || MACTOOL_UI_TEST_HOST
import AppKit

extension ClipboardController {
    /// Only called in UI test mode, where the library is an in-memory database.
    func seedPanelUITestHistory() throws {
        var rows = (0..<40).map { index in
            ClipboardArchive.Entry(id: "fixture-\(index)", title: "记录-\(index)", source: "com.test",
                                   created: Double(100 - index), lastUsed: Double(100 - index), pinned: false,
                                   kind: "text", fingerprint: "fixture-\(index)",
                                   formats: [[NSPasteboard.PasteboardType.string.rawValue: Data("正文-\(index)\n完整预览内容".utf8)]])
        }
        let image = NSImage(size: NSSize(width: 160, height: 100), flipped: false) { rect in
            NSColor.systemTeal.setFill()
            rect.fill()
            return true
        }
        if let data = image.tiffRepresentation {
            rows.append(ClipboardArchive.Entry(id: "fixture-image", title: "图片预览样本", source: "com.test",
                                               created: 0, lastUsed: 0, pinned: false, kind: "image", fingerprint: "fixture-image",
                                               formats: [[NSPasteboard.PasteboardType.tiff.rawValue: data]]))
        }
        _ = try library?.importArchive(ClipboardArchive(entries: rows))
    }
}

#endif
