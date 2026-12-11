#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
import AppKit
import UniformTypeIdentifiers

enum FinderSelection {
    /// Returns the URL when Finder has exactly one image file selected,
    /// otherwise nil. Triggers the Apple Events permission prompt on first
    /// use; permission and script failures are reported separately from an empty selection.
    static func currentImageFileURL() throws -> URL? {
        let urls = try currentSelectionURLs()
        guard urls.count == 1, let url = urls.first else { return nil }
        guard isImage(url) else { return nil }
        return url
    }

    /// Returns every image file currently selected in Finder, preserving
    /// Finder's selection order and ignoring non-image files.
    static func currentImageFileURLs() throws -> [URL] {
        try currentSelectionURLs().filter(isImage)
    }

    /// Returns every regular file currently selected in Finder, preserving
    /// Finder's selection order and excluding folders or other containers.
    static func currentFileURLs() throws -> [URL] {
        try currentSelectionURLs().filter { url in
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            return values?.isRegularFile == true
        }
    }

    /// Clears Finder's current selection. Used by pin mode so the same source
    /// is not re-pinned. Silently no-ops on any failure.
    static func clearSelection() {
        let source = """
        tell application "Finder"
            set selection to {}
        end tell
        """
        guard let script = NSAppleScript(source: source) else { return }
        var error: NSDictionary?
        script.executeAndReturnError(&error)
    }

    private static func currentSelectionURLs() throws -> [URL] {
        let source = """
        tell application "Finder"
            set sel to selection
            set out to {}
            repeat with f in sel
                try
                    set end of out to POSIX path of (f as alias)
                end try
            end repeat
            return out
        end tell
        """

        guard let script = NSAppleScript(source: source) else { throw FinderSelectionError.scriptUnavailable }
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        if let error {
            let code = (error[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? -1
            throw FinderSelectionError(code: code)
        }

        var urls: [URL] = []
        // AppleScript returns a list descriptor; items are 1-indexed.
        let count = result.numberOfItems
        if count == 0 { return [] }
        for i in 1...count {
            if let path = result.atIndex(i)?.stringValue {
                urls.append(URL(fileURLWithPath: path))
            }
        }
        return urls
    }

    private static func isImage(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.contentTypeKey])
        guard let type = values?.contentType else { return false }
        return type.conforms(to: .image)
    }
}

/// Empty selection is a successful query; failures must reach the caller.
enum FinderSelectionError: LocalizedError, Equatable {
    case permissionDenied, scriptUnavailable, executionFailed(Int)

    init(code: Int) {
        self = code == -1743 ? .permissionDenied : .executionFailed(code)
    }

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "Finder 自动化未获授权。请在 MacTool 的“权限与系统”中授权 Finder 后重试。"
        case .scriptUnavailable:
            "无法创建 Finder 查询，请重新打开 MacTool 后重试。"
        case .executionFailed(let code):
            "读取 Finder 选中文件失败（\(code)），请确认 Finder 已打开后重试。"
        }
    }
}

#endif
