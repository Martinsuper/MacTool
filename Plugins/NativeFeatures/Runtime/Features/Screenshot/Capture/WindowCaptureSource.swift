#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  WindowCaptureSource.swift
//  MacTool
//
//  Adapted from capcap (https://github.com/realskyrin/capcap)
//  Copyright (c) 2026 realskyrin — MIT License

import AppKit
import ScreenCaptureKit

typealias WindowImageLoader = @Sendable (CGWindowID, NSSize) async throws -> NSImage?

/// Fresh enumeration for one frozen capture session, shared by hover requests.
/// Unlike the display cache, this never reuses windows from an earlier session.
final class WindowCaptureSource: @unchecked Sendable {
    private let contentTask = Task.detached(priority: .userInitiated) {
        ShareableContentBox(content: try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true))
    }

    static func makeLoader() -> WindowImageLoader {
        let source = WindowCaptureSource()
        return { windowID, pointSize in
            let content = try await source.contentTask.value.content
            try Task.checkCancellation()
            // A window may appear between the CG and SCK enumerations. Refresh
            // on a miss rather than caching that absence for the whole session.
            return try await ScreenCapturer.captureWindowAsync(
                windowID: windowID,
                pointSize: pointSize,
                preparedContent: content.windows.contains { $0.windowID == windowID } ? content : nil
            )
        }
    }

    deinit { contentTask.cancel() }
}

/// One-shot hovered-window capture task with debounce and deadline. Hover
/// prefetch passes `debounce: true` so quickly moving across windows does not
/// spam SCScreenshotManager with full-window requests.
enum WindowCaptureTask {
    static func capture(
        windowID: CGWindowID,
        pointSize: NSSize,
        timeout: TimeInterval,
        loader: @escaping WindowImageLoader,
        debounce: Bool = false
    ) -> Task<NSImage?, Never> {
        Task.detached(priority: .userInitiated) {
            do {
                if debounce { try await Task.sleep(nanoseconds: 80_000_000) }
                try Task.checkCancellation()
                return try await AsyncDeadline.run(seconds: timeout) {
                    try await loader(windowID, pointSize)
                }
            } catch { return nil }
        }
    }
}

#endif
