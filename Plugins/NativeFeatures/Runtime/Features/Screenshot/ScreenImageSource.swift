#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
import AppKit
import ScreenCaptureKit

enum ScreenSelection {
    case area(display: CGDirectDisplayID, rect: CGRect)
    case window(CGWindowID)

    var screenLocation: CGPoint? {
        if case let .area(display, rect) = self {
            let screen = CGDisplayBounds(display)
            return CGPoint(x: screen.minX + rect.midX, y: screen.minY + rect.midY)
        }
        return nil
    }

    var suggestedScrollDistance: Int32 {
        if case let .area(_, rect) = self { return Int32(max(3, min(1500, rect.height * 0.72))) }
        return 350
    }
}

enum ScreenImageSource {
    static let pixelLimit = 36_000_000

    @MainActor
    static func capture(_ selection: ScreenSelection) async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        let filter: SCContentFilter
        let dimensions: CGSize
        let config = SCStreamConfiguration()
        switch selection {
        case let .area(id, rect):
            guard let display = content.displays.first(where: { $0.displayID == id }) else {
                throw CaptureError.missingSource
            }
            let ownApplications = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
            filter = SCContentFilter(display: display, excludingApplications: ownApplications, exceptingWindows: [])
            let bounds = CGRect(origin: .zero, size: CGDisplayBounds(id).size)
            let clipped = rect.intersection(bounds)
            guard !clipped.isNull, clipped.width >= 2, clipped.height >= 2 else { throw CaptureError.missingSource }
            config.sourceRect = clipped
            dimensions = clipped.size
        case let .window(id):
            guard let window = content.windows.first(where: { $0.windowID == id }) else { throw CaptureError.missingSource }
            filter = SCContentFilter(desktopIndependentWindow: window)
            config.ignoreShadowsSingleWindow = true
            dimensions = window.frame.size
        }
        var scale = max(1, Double(filter.pointPixelScale))
        if dimensions.width * dimensions.height * scale * scale > Double(pixelLimit) {
            scale = sqrt(Double(pixelLimit) / (dimensions.width * dimensions.height))
        }
        config.width = max(2, Int(dimensions.width * scale))
        config.height = max(2, Int(dimensions.height * scale))
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try Task.checkCancellation()
        return image
    }
}

enum CaptureError: LocalizedError {
    case missingSource, encoding, noText, noQRCode, selection, offline, response(Int), configuration, unavailable
    var errorDescription: String? {
        switch self {
        case .missingSource: "截图来源已关闭或显示器已断开。"
        case .encoding: "无法生成图片文件。"
        case .noText: "图片中未识别到文字。"
        case .noQRCode: "图片中未检测到二维码。"
        case .selection: "Finder 中没有可用的选中文件，请先选中要上传的文件。"
        case .offline: "无法连接到所选服务，请检查网络与配置。"
        case .response(let status): "服务请求失败（HTTP \(status)）。"
        case .configuration: "请先检查服务地址和凭据。"
        case .unavailable: "当前系统或服务无法完成操作。"
        }
    }
}

@MainActor
final class ScreenSelectionOverlay {
    private struct WindowHit {
        let id: CGWindowID
        let frame: CGRect
    }

    private var panels: [NSPanel] = []
    private var completion: ((ScreenSelection?) -> Void)?
    private let windows: [WindowHit]
    private var displayObserver: NSObjectProtocol?

    init(completion: @escaping (ScreenSelection?) -> Void) {
        self.completion = completion
        windows = Self.onScreenWindows()
        displayObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.close() } }
    }

    func show() {
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
            let display = number.uint32Value
            let global = CGDisplayBounds(display)
            let view = SelectionSurface(frame: CGRect(origin: .zero, size: screen.frame.size))
            view.hover = { [weak self] point in
                let cursor = CGPoint(x: global.minX + point.x, y: global.minY + point.y)
                guard let hit = self?.window(at: cursor) else { return nil }
                return hit.frame.offsetBy(dx: -global.minX, dy: -global.minY).intersection(viewBounds(global.size))
            }
            view.choose = { [weak self] rect, point in
                if let rect { self?.close(with: .area(display: display, rect: rect)); return }
                let cursor = CGPoint(x: global.minX + point.x, y: global.minY + point.y)
                if let hit = self?.window(at: cursor) { self?.close(with: .window(hit.id)) }
            }
            view.cancel = { [weak self] in self?.close() }

            let panel = SelectionPanel(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            panel.isOpaque = false
            panel.isReleasedWhenClosed = false
            panel.hasShadow = false
            panel.backgroundColor = .clear
            panel.acceptsMouseMovedEvents = true
            panel.contentView = view
            panel.makeFirstResponder(view)
            panel.orderFrontRegardless()
            panels.append(panel)
        }
        guard !panels.isEmpty else { close(); return }
        let cursor = NSEvent.mouseLocation
        (panels.first(where: { $0.frame.contains(cursor) }) ?? panels.first)?.makeKey()
    }

    func close(with selection: ScreenSelection? = nil) {
        if let displayObserver { NotificationCenter.default.removeObserver(displayObserver) }
        displayObserver = nil
        for panel in panels { panel.orderOut(nil) }
        panels.removeAll()
        let handler = completion
        completion = nil
        handler?(selection)
    }

    private func window(at point: CGPoint) -> WindowHit? {
        windows.first { $0.frame.contains(point) }
    }

    private static func onScreenWindows() -> [WindowHit] {
        let owner = ProcessInfo.processInfo.processIdentifier
        guard let ordered = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return [] }
        return ordered.compactMap { entry in
            guard let id = entry[kCGWindowNumber as String] as? NSNumber,
                  let process = entry[kCGWindowOwnerPID as String] as? NSNumber, process.int32Value != owner,
                  let layer = entry[kCGWindowLayer as String] as? NSNumber, layer.intValue == 0,
                  let raw = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: raw as CFDictionary),
                  bounds.width > 25, bounds.height > 25 else { return nil }
            return WindowHit(id: id.uint32Value, frame: bounds)
        }
    }
}

private func viewBounds(_ size: CGSize) -> CGRect { CGRect(origin: .zero, size: size) }

private final class SelectionPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

private final class SelectionSurface: NSView {
    var hover: ((CGPoint) -> CGRect?)?
    var choose: ((CGRect?, CGPoint) -> Void)?
    var cancel: (() -> Void)?
    private var tracking: NSTrackingArea?
    private var origin: CGPoint?
    private var highlight: CGRect?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect, .cursorUpdate], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func cursorUpdate(with event: NSEvent) { NSCursor.crosshair.set() }

    override func mouseMoved(with event: NSEvent) {
        guard origin == nil else { return }
        highlight = hover?(point(event))
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        if origin == nil { highlight = nil; needsDisplay = true }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        origin = point(event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let origin else { return }
        highlight = dragRect(origin, point(event))
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let end = point(event)
        let selected = origin.map { dragRect($0, end) }
        origin = nil
        if let selected, selected.width >= 4, selected.height >= 4 {
            choose?(selected, end)
        } else {
            choose?(nil, end)
        }
    }

    override func rightMouseDown(with event: NSEvent) { cancel?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { cancel?() } else { super.keyDown(with: event) }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let shade = NSBezierPath(rect: bounds)
        if let highlight, !highlight.isNull { shade.appendRect(highlight) }
        shade.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.32).setFill()
        shade.fill()
        if let highlight, !highlight.isNull, highlight.width > 0, highlight.height > 0 {
            NSColor.controlAccentColor.setStroke()
            let border = NSBezierPath(rect: highlight)
            border.lineWidth = 2
            border.stroke()
        }
    }

    private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    private func dragRect(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y)).intersection(bounds)
    }
}

#endif
