#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
// Classic screenshot module restored from v1.0.6. Structural split done:
// text-pin views, image layout, content view and toolbars live in Pin*.swift siblings.
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
import AppKit

/// Where a pinned image was loaded from — drives the X-key "close and clear
/// source" behavior so a stale Finder selection or clipboard image won't keep
/// re-pinning on the next hotkey press.
enum PinSource {
    case finder
    case clipboard
    case clipboardText
}

/// A borderless, always-on-top window that holds a pinned image. Unlike a plain
/// borderless `NSWindow` it can become key, so it receives keystrokes: Esc
/// closes it, X closes it and clears the source it came from.
final class PinWindow: NSWindow {
    /// Set when the pin came from a hotkey press. nil for editor-created pins,
    /// which have no external source to clear.
    var pinSource: PinSource?
    /// Keeps a Finder batch import's decoded bytes reserved while the pin is
    /// on screen. Releasing it on dismiss returns the P0 memory budget
    /// (PASI-157 v2 §9.2).
    var memoryLease: ImportMemoryLease?

    override var canBecomeKey: Bool { true }

    override func resignKey() {
        super.resignKey()
        (contentView as? TextPinContentView)?.commitTextEditingIfNeeded()
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 7: // X — close and clear the originating source.
            dismissClearingSource()
        case 53: // Esc — close only.
            dismiss()
        default:
            super.keyDown(with: event)
        }
    }

    /// Tears the window down and drops it from the manager so it deallocates.
    func dismiss() {
        orderOut(nil)
        contentView = nil
        memoryLease = nil
        PinWindowManager.shared.remove(self)
    }

    func dismissClearingSource() {
        clearSource()
        dismiss()
    }

    private func clearSource() {
        switch pinSource {
        case .finder:
            FinderSelection.clearSelection()
        case .clipboard, .clipboardText:
            ClipboardImageSource.clear()
        case nil:
            break
        }
    }
}

/// Builds pinned-image windows. Used by the editor's pin button and by the
/// source-specific global pin hotkeys.
enum PinLauncher {
    private static let stackOffset = NSSize(width: 28, height: -28)
    private static let maxDistinctStackOffsets = 8

    /// Pins images currently selected in Finder. This shortcut is intentionally
    /// source-specific: it does not fall back to the clipboard.
    ///
    /// The call only opens the batch gate and requests the first toast; Finder
    /// selection, decoding and window creation continue in the background
    /// (PASI-156 / PASI-157 v2 §9).
    @MainActor
    @discardableResult
    static func pinSelectedImagesIfAvailable() -> Bool {
        FinderPinImportCoordinator.shared.start()
    }

    /// Presents a single decoded image from a Finder batch, preserving the
    /// selection order via `stackIndex` and the geometry captured at trigger
    /// time. The lease is owned by the pin window until it is dismissed.
    static func presentDecodedImage(
        _ decoded: DecodedImage,
        stackIndex: Int,
        baseOrigin: NSPoint,
        layout: PinLayoutContext
    ) {
        let size = layout.fittedSize(for: decoded.image.size)
        let origin = layout.stackedOrigin(baseOrigin: baseOrigin, index: stackIndex, size: size)
        makeWindow(
            image: decoded.image,
            size: size,
            origin: origin,
            source: .finder,
            saveToHistory: true,
            memoryLease: decoded.memoryLease,
            displayPreview: decoded.displayPreview
        )
    }

    /// Pins the image currently on the clipboard. This shortcut is
    /// source-specific: it does not check the Finder selection.
    @discardableResult
    static func pinClipboardImageIfAvailable() -> Bool {
        guard let image = ClipboardImageSource.currentImage() else {
            ScreenshotToast.show(message: L10n.clipboardImagePinNoImage)
            return false
        }

        pin(image: image, source: .clipboard)
        ScreenshotToast.show(message: L10n.pinFromClipboardHint)
        return true
    }

    /// Pins plain text currently on the clipboard as an editable text view.
    @discardableResult
    static func pinClipboardTextIfAvailable() -> Bool {
        guard let text = ClipboardTextSource.currentText() else {
            ScreenshotToast.show(message: L10n.clipboardTextPinNoText)
            return false
        }

        pin(text: text, source: .clipboardText)
        ScreenshotToast.show(message: L10n.pinFromClipboardTextHint)
        return true
    }

    /// Creates a floating pinned window for `image`. When `origin` is nil the
    /// window is centered on the screen under the cursor. Oversized images are
    /// scaled down to fit the screen. The original image is saved to history
    /// unless the caller is pinning an existing history entry.
    static func pin(
        image: NSImage,
        at origin: NSPoint? = nil,
        source: PinSource? = nil,
        saveToHistory: Bool = true
    ) {
        let screen = activeScreen()
        let size = fittedSize(for: image.size, on: screen)
        let frameOrigin = origin ?? centeredOrigin(for: size, on: screen)

        makeWindow(
            image: image,
            size: size,
            origin: frameOrigin,
            source: source,
            saveToHistory: saveToHistory
        )
    }

    /// Creates a floating editable text pin backed by a regular AppKit text view.
    static func pin(text: String, at origin: NSPoint? = nil, source: PinSource? = nil) {
        let previewText = TextPinLayout.previewText(text)
        guard !previewText.isEmpty else { return }
        let screen = activeScreen()
        let size = TextPinLayout.size(
            for: previewText,
            maxWidth: TextPinLayout.maxWidth(on: screen)
        )
        let fittedSize = fittedSize(for: size, on: screen)
        let frameOrigin = origin ?? centeredOrigin(for: fittedSize, on: screen)

        makeTextWindow(text: previewText, size: fittedSize, origin: frameOrigin, source: source)
    }

    private static func pin(images: [NSImage], source: PinSource) {
        let screen = activeScreen()
        let pins = images.compactMap { image -> (image: NSImage, size: NSSize)? in
            let size = fittedSize(for: image.size, on: screen)
            guard size.width > 0, size.height > 0 else { return nil }
            return (image, size)
        }
        guard let first = pins.first else { return }

        let baseOrigin = centeredOrigin(for: first.size, on: screen)
        for (index, pin) in pins.enumerated() {
            let origin = stackedOrigin(baseOrigin: baseOrigin, index: index, size: pin.size, on: screen)
            makeWindow(
                image: pin.image,
                size: pin.size,
                origin: origin,
                source: source,
                saveToHistory: true
            )
        }
    }

    private static func makeWindow(
        image: NSImage,
        size: NSSize,
        origin: NSPoint,
        source: PinSource?,
        saveToHistory: Bool,
        memoryLease: ImportMemoryLease? = nil,
        displayPreview: ImageDisplayPreview? = nil
    ) {
        let window = PinWindow(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.level = .floating
        if SCDefaults.pinAcrossSpaces {
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        }
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isMovableByWindowBackground = false
        window.acceptsMouseMovedEvents = true
        // A transparent image already owns its visible silhouette (and window
        // captures commonly include their own soft shadow inside transparent
        // padding). Asking WindowServer for another shadow outlines the pin's
        // rectangular backing window, leaving a dark seam just outside the
        // image's original shadow. Keep the native lift for opaque screenshots
        // only; transparent pins must composite exactly as their pixels specify.
        window.hasShadow = shouldUseSystemWindowShadow(for: image)
        window.isReleasedWhenClosed = false
        window.pinSource = source
        window.memoryLease = memoryLease

        let contentView = PinContentView(frame: NSRect(origin: .zero, size: size))
        contentView.image = image
        contentView.importDisplayPreview = displayPreview
        contentView.pinWindow = window
        window.contentView = contentView

        PinWindowManager.shared.add(window)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(contentView)

        if saveToHistory {
        // capcap 会写入截图历史；MacTool MVP 不做历史库，跳过。
        }
    }

    private static func makeTextWindow(
        text: String,
        size: NSSize,
        origin: NSPoint,
        source: PinSource?
    ) {
        let window = PinWindow(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.level = .floating
        if SCDefaults.pinAcrossSpaces {
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        }
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isMovableByWindowBackground = false
        window.acceptsMouseMovedEvents = true
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        window.pinSource = source

        let contentView = TextPinContentView(
            text: text,
            frame: NSRect(origin: .zero, size: size)
        )
        contentView.pinWindow = window
        window.contentView = contentView

        PinWindowManager.shared.add(window)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(contentView)
    }

    // MARK: - Helpers

    private static func activeScreen() -> NSScreen {
        let cursor = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(cursor) })
            ?? NSScreen.main
            ?? NSScreen.screens[0]
    }

    static func shouldUseSystemWindowShadow(for image: NSImage) -> Bool {
        guard let cgImage = image.cgImagePreservingBacking() else { return true }

        switch cgImage.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return true
        default:
            break
        }

        let maxX = cgImage.width - 1
        let maxY = cgImage.height - 1
        guard maxX >= 0, maxY >= 0 else { return true }

        let samplePoints = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: maxX, y: 0),
            CGPoint(x: 0, y: maxY),
            CGPoint(x: maxX, y: maxY),
            CGPoint(x: maxX / 2, y: 0),
            CGPoint(x: maxX / 2, y: maxY),
            CGPoint(x: 0, y: maxY / 2),
            CGPoint(x: maxX, y: maxY / 2)
        ]

        for point in samplePoints {
            guard let alpha = alphaValue(in: cgImage, at: point) else { return true }
            if alpha < 255 {
                return false
            }
        }
        return true
    }

    private static func alphaValue(in image: CGImage, at point: CGPoint) -> UInt8? {
        guard let pixelImage = image.cropping(to: CGRect(origin: point, size: CGSize(width: 1, height: 1))) else {
            return nil
        }

        var pixel = [UInt8](repeating: 0, count: 4)
        let didDraw = pixel.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return false
            }
            context.draw(pixelImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        return didDraw ? pixel[3] : nil
    }

    /// Scales `size` down to fit within the active screen (with a margin),
    /// keeping the aspect ratio. Returns it unchanged when it already fits.
    private static func fittedSize(for size: NSSize, on screen: NSScreen) -> NSSize {
        guard size.width > 0, size.height > 0 else { return size }
        let frame = screen.visibleFrame
        let maxWidth = max(200, frame.width - 80)
        let maxHeight = max(200, frame.height - 80)
        let ratio = min(1.0, min(maxWidth / size.width, maxHeight / size.height))
        if ratio >= 1.0 { return size }
        return NSSize(width: floor(size.width * ratio), height: floor(size.height * ratio))
    }

    private static func centeredOrigin(for size: NSSize, on screen: NSScreen) -> NSPoint {
        let frame = screen.visibleFrame
        return NSPoint(
            x: frame.midX - size.width / 2,
            y: frame.midY - size.height / 2
        )
    }

    private static func stackedOrigin(
        baseOrigin: NSPoint,
        index: Int,
        size: NSSize,
        on screen: NSScreen
    ) -> NSPoint {
        let distinctIndex = index % maxDistinctStackOffsets
        let wrapIndex = index / maxDistinctStackOffsets
        let proposed = NSPoint(
            x: baseOrigin.x + CGFloat(distinctIndex) * stackOffset.width + CGFloat(wrapIndex) * 10,
            y: baseOrigin.y + CGFloat(distinctIndex) * stackOffset.height - CGFloat(wrapIndex) * 10
        )
        return clampedOrigin(proposed, size: size, on: screen)
    }

    private static func clampedOrigin(_ origin: NSPoint, size: NSSize, on screen: NSScreen) -> NSPoint {
        let frame = screen.visibleFrame
        let maxX = max(frame.minX, frame.maxX - size.width)
        let maxY = max(frame.minY, frame.maxY - size.height)
        return NSPoint(
            x: min(max(origin.x, frame.minX), maxX),
            y: min(max(origin.y, frame.minY), maxY)
        )
    }
}

// MARK: - Pin Window Manager (retains all pinned windows)

final class PinWindowManager: @unchecked Sendable {
    // 窗口管理均在主线程进行，单例引用不可变。
    nonisolated(unsafe) static let shared = PinWindowManager()
    private var windows: [NSWindow] = []

    func add(_ window: NSWindow) {
        windows.append(window)
    }

    func remove(_ window: NSWindow) {
        windows.removeAll { $0 === window }
    }
}

#endif
