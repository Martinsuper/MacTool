#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 EditWindowController.swift 拆分（结构性拆分，消除单文件巨型类型堆叠）；
//  类型可见性由 file-private 放宽为 internal 以跨文件引用。
import AppKit
import Carbon
import QuartzCore
import UniformTypeIdentifiers

final class SelectionChromeOverlay: NSView {
    weak var selectionView: SelectionView?

    private(set) var selectionRectInView: NSRect = .zero
    private(set) var isActiveAndVisible: Bool = false

    private let accentColor = NSColor(red: 0, green: 212.0/255.0, blue: 106.0/255.0, alpha: 1.0)
    private let handleSize: CGFloat = 8
    private let handleHitSize: CGFloat = 12
    private let borderWidth: CGFloat = 2.0
    private let dashPattern: [CGFloat] = [6, 4]

    private var dragHandle: SelectionView.HandlePosition?
    private var dragOriginalRect: NSRect = .zero

    override var isFlipped: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func update(rect: NSRect, active: Bool) {
        let changed = (rect != selectionRectInView) || (active != isActiveAndVisible)
        selectionRectInView = rect
        isActiveAndVisible = active
        if changed {
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard isActiveAndVisible else { return }
        let positions = SelectionView.handlePositions(for: selectionRectInView)
        for (index, handle) in SelectionView.HandlePosition.allCases.enumerated() {
            let position = positions[index]
            let cursorRect = NSRect(
                x: position.x - handleHitSize / 2,
                y: position.y - handleHitSize / 2,
                width: handleHitSize,
                height: handleHitSize
            ).intersection(bounds)
            if !cursorRect.isNull {
                addCursorRect(
                    cursorRect,
                    cursor: SelectionView.cursorForHandle(handle)
                )
            }
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isActiveAndVisible else { return nil }
        // `point` is in the superview's coordinate space.
        let local = convert(point, from: superview)
        guard SelectionView.hitTestHandle(
            point: local,
            rect: selectionRectInView,
            hitSize: handleHitSize
        ) != nil else {
            return nil
        }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let handle = SelectionView.hitTestHandle(
            point: point,
            rect: selectionRectInView,
            hitSize: handleHitSize
        ) else { return }
        dragHandle = handle
        dragOriginalRect = selectionRectInView
        SelectionView.setCursorForHandle(handle)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let handle = dragHandle, let selectionView else { return }
        SelectionView.setCursorForHandle(handle)
        let point = convert(event.locationInWindow, from: nil)
        selectionView.resizeByExternalDrag(
            handle: handle,
            originalRect: dragOriginalRect,
            currentPoint: point
        )
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        defer {
            dragHandle = nil
            updateCursor(at: point)
        }
        guard dragHandle != nil, let selectionView else { return }
        selectionView.finalizeExternalResize()
    }

    override func mouseMoved(with event: NSEvent) {
        guard isActiveAndVisible else { return }
        updateCursor(at: convert(event.locationInWindow, from: nil))
    }

    private func updateCursor(at point: NSPoint) {
        guard isActiveAndVisible else { return }
        if let handle = SelectionView.hitTestHandle(
            point: point,
            rect: selectionRectInView,
            hitSize: handleHitSize
        ) {
            SelectionView.setCursorForHandle(handle)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isActiveAndVisible,
              selectionRectInView.width > 0,
              selectionRectInView.height > 0,
              let context = NSGraphicsContext.current?.cgContext
        else { return }

        let rect = selectionRectInView
        context.saveGState()
        defer { context.restoreGState() }

        context.setStrokeColor(accentColor.cgColor)
        context.setLineWidth(borderWidth)
        context.setLineDash(phase: 0, lengths: dashPattern)
        context.stroke(rect.insetBy(dx: -1, dy: -1))
        context.setLineDash(phase: 0, lengths: [])

        for pos in SelectionView.handlePositions(for: rect) {
            let handleRect = NSRect(
                x: pos.x - handleSize / 2,
                y: pos.y - handleSize / 2,
                width: handleSize,
                height: handleSize
            )
            context.setFillColor(accentColor.cgColor)
            context.fillEllipse(in: handleRect)
        }

        // The SelectionView draws its own size label underneath, but the
        // editor image/beautify frame covers it. Re-draw it here, above the
        // frame, preserving the original-pixel label used by fixed images.
        SelectionView.drawSizeLabel(
            context: context,
            rect: rect,
            text: selectionView?.selectionSizeLabelOverride
        )
    }
}

#endif
