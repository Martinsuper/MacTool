#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 EditCanvasView 主体拆出的扩展（结构性拆分）。
import AppKit

extension EditCanvasView {
    // MARK: - Selection handles

    /// Padded bounding rect (unrotated) used as the dashed selection box and
    /// as the anchor for the rotate / delete / edit handles.
    func selectionBox(for annotation: Annotation) -> NSRect {
        annotation.boundingRect.insetBy(
            dx: -EditCanvasView.selectionBoxPad,
            dy: -EditCanvasView.selectionBoxPad
        )
    }

    /// Apply the annotation's rotation (around its bounding-rect mid) to a
    /// point expressed in the unrotated frame, returning the canvas-space
    /// position. Used to place screen-space chrome (rotation handle, delete
    /// button) at corners that follow the rotated annotation.
    func rotated(_ point: NSPoint, for annotation: Annotation) -> NSPoint {
        let rect = annotation.boundingRect
        let cx = rect.midX
        let cy = rect.midY
        let rot = annotation.supportsRotation ? annotation.rotation : 0
        let dx = point.x - cx
        let dy = point.y - cy
        let cosR = cos(rot)
        let sinR = sin(rot)
        return NSPoint(
            x: cx + dx * cosR - dy * sinR,
            y: cy + dx * sinR + dy * cosR
        )
    }

    /// Center of the rotation handle in canvas coordinates. Sits above the
    /// annotation's (rotated) top-center so it tracks the annotation as it
    /// rotates and stays visible at any angle.
    func rotationHandleCenter(for annotation: Annotation) -> NSPoint {
        let box = selectionBox(for: annotation)
        let unrotatedTop = NSPoint(
            x: box.midX,
            y: box.maxY + EditCanvasView.rotateHandleOffset
        )
        return rotated(unrotatedTop, for: annotation)
    }

    /// Where the rotation tether meets the box edge, in canvas space.
    func rotationTetherAnchor(for annotation: Annotation) -> NSPoint {
        let box = selectionBox(for: annotation)
        let unrotated = NSPoint(x: box.midX, y: box.maxY + 2)
        return rotated(unrotated, for: annotation)
    }

    /// Top-right corner of the dashed box in canvas space. Anchors the
    /// stack of action buttons (delete, edit).
    func topRightCorner(for annotation: Annotation) -> NSPoint {
        let box = selectionBox(for: annotation)
        return rotated(NSPoint(x: box.maxX, y: box.maxY), for: annotation)
    }

    /// Curve handle position for any annotation that supports curving its
    /// shaft (arrows and numbered badges with an arrow). Falls back to the
    /// visual midpoint when no `controlPoint` is set so a fresh straight
    /// shaft still has a grabbable bend point.
    func curveHandleCenter(for annotation: Annotation) -> NSPoint? {
        if let arrow = annotation as? ArrowAnnotation {
            return arrow.curveHandlePoint
        }
        if let number = annotation as? NumberAnnotation {
            return number.curveHandlePoint
        }
        return nil
    }

    /// Tip handle position for numbered badges. Anchors at `tip` when set;
    /// otherwise places a "stub" handle just outside the badge so the user
    /// can pull a fresh arrow out without re-creating the annotation.
    /// Stub sits above the badge — the right side is reserved for the
    /// close button stack.
    func tipHandleCenter(for annotation: Annotation) -> NSPoint? {
        guard let number = annotation as? NumberAnnotation else { return nil }
        if let tip = number.tip {
            return tip
        }
        return NSPoint(
            x: number.center.x,
            y: number.center.y + number.arrowMinDistance + 4
        )
    }

    /// Text callout handle. It starts below the bubble, then moves to the arrow
    /// tip once the user has pulled one out.
    func textCalloutHandleCenter(for annotation: Annotation) -> NSPoint? {
        guard let text = annotation as? TextAnnotation, text.hasCallout else { return nil }
        return rotated(text.calloutHandlePoint, for: annotation)
    }

    /// A second callout leader starts as an add handle to the left of the
    /// bubble, away from the primary bottom handle and rotation/action chrome.
    func secondTextCalloutHandleCenter(for annotation: Annotation) -> NSPoint? {
        guard let text = annotation as? TextAnnotation, text.hasCallout else { return nil }
        return rotated(text.secondCalloutHandlePoint, for: annotation)
    }

    /// Center source control for a magnifier. It starts in the middle of the
    /// lens, then follows the detached sample point after the user drags it.
    func magnifierSourceHandleCenter(for annotation: Annotation) -> NSPoint? {
        guard let magnifier = annotation as? MagnifierAnnotation else { return nil }
        return magnifier.sourceCenter ?? magnifier.center
    }

    /// Start (tail) endpoint handle for a straight/curved arrow or a line —
    /// sits at the `startPoint` so the user can re-anchor that end.
    func arrowStartHandleCenter(for annotation: Annotation) -> NSPoint? {
        if let arrow = annotation as? ArrowAnnotation { return arrow.startPoint }
        if let line = annotation as? LineAnnotation { return line.startPoint }
        return nil
    }

    /// End endpoint handle — sits at the `endPoint` of an arrow or line so
    /// the user can redirect / re-extend it without rebuilding the mark.
    func arrowEndHandleCenter(for annotation: Annotation) -> NSPoint? {
        if let arrow = annotation as? ArrowAnnotation { return arrow.endPoint }
        if let line = annotation as? LineAnnotation { return line.endPoint }
        return nil
    }

    /// Delete button rect — always present in adjust mode.
    func deleteButtonRect(for annotation: Annotation) -> NSRect {
        let s = EditCanvasView.actionButtonSize
        let topRight = topRightCorner(for: annotation)
        return NSRect(
            x: topRight.x + 4,
            y: topRight.y - s,
            width: s,
            height: s
        )
    }

    /// Edit (pencil) button rect — only meaningful for text annotations.
    func editButtonRect(for annotation: Annotation) -> NSRect? {
        guard annotation is TextAnnotation else { return nil }
        let s = EditCanvasView.actionButtonSize
        let topRight = topRightCorner(for: annotation)
        return NSRect(
            x: topRight.x + 4,
            y: topRight.y - s * 2 - 4,
            width: s,
            height: s
        )
    }

    /// One of the two +/- stepper buttons under a numbered badge.
    /// `.decrement` is the left button, `.increment` the right. They are
    /// anchored to the badge circle (not the bounding box) so they hug the
    /// glyph regardless of any arrow. nil for non-number annotations.
    func numberStepButtonRect(for annotation: Annotation, increment: Bool) -> NSRect? {
        guard let number = annotation as? NumberAnnotation else { return nil }
        let s = EditCanvasView.numberStepButtonSize
        let gap: CGFloat = 4 // spacing between the two buttons
        let dropBelow: CGFloat = 7 // clearance under the badge circle
        let centerY = number.center.y - number.radius - dropBelow - s / 2
        let centerX = increment
            ? number.center.x + gap / 2 + s / 2
            : number.center.x - gap / 2 - s / 2
        return NSRect(x: centerX - s / 2, y: centerY - s / 2, width: s, height: s)
    }

    /// +/- buttons under a selected magnifier. Uses the same visual language
    /// as numbered-badge steppers, but controls the lens' sampling scale.
    func magnifierZoomButtonRect(for annotation: Annotation, increment: Bool) -> NSRect? {
        guard let magnifier = annotation as? MagnifierAnnotation else { return nil }
        let s = EditCanvasView.numberStepButtonSize
        let gap: CGFloat = 4
        let dropBelow: CGFloat = 9
        let centerY = magnifier.center.y - magnifier.radius - dropBelow - s / 2
        let centerX = increment
            ? magnifier.center.x + gap / 2 + s / 2
            : magnifier.center.x - gap / 2 - s / 2
        return NSRect(x: centerX - s / 2, y: centerY - s / 2, width: s, height: s)
    }

    func drawHoverHighlight(for annotation: Annotation, in context: CGContext) {
        if drawsHoverBody(for: annotation) {
            context.saveGState()
            context.setAlpha(0.96)
            context.setShadow(
                offset: .zero,
                blur: 5,
                color: EditCanvasView.hoverColor.withAlphaComponent(0.45).cgColor
            )
            annotation
                .withColor(EditCanvasView.hoverColor)
                .drawApplyingTransforms(in: context, bounds: bounds)
            context.restoreGState()
        } else {
            drawHoverFrame(for: annotation, in: context)
        }
    }

    func drawsHoverBody(for annotation: Annotation) -> Bool {
        switch annotation {
        case let rect as RectAnnotation:
            return !rect.filled
        case let ellipse as EllipseAnnotation:
            return !ellipse.filled
        case is PenAnnotation,
             is MarkerAnnotation,
             is ArrowAnnotation,
             is LineAnnotation,
             is NumberAnnotation,
             is MagnifierAnnotation:
            return true
        default:
            return false
        }
    }

    func drawHoverFrame(for annotation: Annotation, in context: CGContext) {
        let box = annotation.boundingRect.insetBy(
            dx: -EditCanvasView.hoverBoxPad,
            dy: -EditCanvasView.hoverBoxPad
        )
        guard box.width > 0, box.height > 0 else { return }

        let needsRotation = annotation.supportsRotation && annotation.rotation != 0
        context.saveGState()
        if needsRotation {
            let rect = annotation.boundingRect
            context.translateBy(x: rect.midX, y: rect.midY)
            context.rotate(by: annotation.rotation)
            context.translateBy(x: -rect.midX, y: -rect.midY)
        }

        let cornerRadius = min(7, max(3, min(box.width, box.height) * 0.18))
        let path = CGPath(
            roundedRect: box,
            cornerWidth: cornerRadius,
            cornerHeight: cornerRadius,
            transform: nil
        )
        context.setFillColor(EditCanvasView.hoverColor.withAlphaComponent(0.10).cgColor)
        context.addPath(path)
        context.fillPath()
        context.setStrokeColor(EditCanvasView.hoverColor.cgColor)
        context.setLineWidth(3)
        context.setLineJoin(.round)
        context.setShadow(
            offset: .zero,
            blur: 4,
            color: EditCanvasView.hoverColor.withAlphaComponent(0.35).cgColor
        )
        context.addPath(path)
        context.strokePath()
        context.restoreGState()
    }

    func drawSelectionOutline(for annotation: Annotation, in context: CGContext) {
        let box = selectionBox(for: annotation)
        let needsRotation = annotation.supportsRotation && annotation.rotation != 0
        context.saveGState()
        if needsRotation {
            let rect = annotation.boundingRect
            context.translateBy(x: rect.midX, y: rect.midY)
            context.rotate(by: annotation.rotation)
            context.translateBy(x: -rect.midX, y: -rect.midY)
        }
        context.setStrokeColor(EditCanvasView.selectionOutlineColor.cgColor)
        context.setLineWidth(1)
        context.setLineDash(phase: 0, lengths: [4, 3])
        context.stroke(box)
        context.restoreGState()
    }

// swiftlint:disable:next function_body_length
    func drawSelectionHandles(for annotation: Annotation, in context: CGContext) {
        // 1. Dashed selection box — rotated with the annotation so it stays
        // wrapped around the visible content at any angle.
        drawSelectionOutline(for: annotation, in: context)

        // 1b. Resize grips — eight dots on the rect's corners + edge mids.
        if isResizable(annotation) {
            for anchor in ResizeAnchor.allCases {
                drawHandleDot(
                    at: resizeHandlePoint(anchor, for: annotation),
                    size: EditCanvasView.resizeHandleSize,
                    fill: NSColor.white.withAlphaComponent(0.95),
                    stroke: accentGreen,
                    in: context
                )
            }
        }

        // 2. Rotation handle — follows the rotated top-center via a dashed
        // tether so the user has a clear pivot point at any angle.
        if annotation.supportsRotation {
            let handleCenter = rotationHandleCenter(for: annotation)
            let tether = rotationTetherAnchor(for: annotation)
            context.saveGState()
            context.setStrokeColor(NSColor.white.withAlphaComponent(0.6).cgColor)
            context.setLineWidth(1)
            context.setLineDash(phase: 0, lengths: [3, 3])
            context.move(to: tether)
            context.addLine(to: handleCenter)
            context.strokePath()
            context.restoreGState()

            drawHandleDot(
                at: handleCenter,
                size: EditCanvasView.rotateHandleSize,
                fill: NSColor(white: 0.12, alpha: 0.94),
                stroke: accentGreen,
                in: context
            )
            drawSymbolGlyph(
                "arrow.triangle.2.circlepath",
                at: handleCenter,
                pointSize: 10,
                in: context
            )
        }

        // 3. Curve handle (arrow only).
        if let cp = curveHandleCenter(for: annotation) {
            drawHandleDot(
                at: cp,
                size: EditCanvasView.curveHandleSize,
                fill: NSColor.white.withAlphaComponent(0.95),
                stroke: accentGreen,
                in: context
            )
        }

        // 4. Tip handle (number only) — pulled out of the badge as an arrow.
        if let tip = tipHandleCenter(for: annotation) {
            drawHandleDot(
                at: tip,
                size: EditCanvasView.tipHandleSize,
                fill: NSColor.white.withAlphaComponent(0.95),
                stroke: accentGreen,
                in: context
            )
        }

        // 4a. Text callout handle — pulls an arrow out from the bubble.
        if let tip = textCalloutHandleCenter(for: annotation) {
            let fill = (annotation as? TextAnnotation)?.color ?? NSColor.white
            drawHandleDot(
                at: tip,
                size: EditCanvasView.textCalloutHandleSize,
                fill: fill,
                stroke: NSColor.white.withAlphaComponent(0.95),
                in: context
            )
        }

        // 4b. Second text-callout add/tip handle. Before the second leader
        // exists, use a green plus so the extra affordance is explicit.
        if let tip = secondTextCalloutHandleCenter(for: annotation),
           let text = annotation as? TextAnnotation {
            let isAddHandle = !text.hasSecondCalloutArrow
            drawHandleDot(
                at: tip,
                size: EditCanvasView.textCalloutHandleSize,
                fill: isAddHandle ? accentGreen : text.color,
                stroke: NSColor.white.withAlphaComponent(0.95),
                in: context
            )
            if isAddHandle {
                drawSymbolGlyph(
                    "plus",
                    at: tip,
                    pointSize: 8,
                    in: context
                )
            }
        }

        // 4c. Magnifier source handle — starts at the lens center and can be
        // pulled out to magnify another part of the captured image.
        if let source = magnifierSourceHandleCenter(for: annotation) {
            drawHandleDot(
                at: source,
                size: EditCanvasView.magnifierSourceHandleSize,
                fill: NSColor.white.withAlphaComponent(0.95),
                stroke: accentGreen,
                in: context
            )
        }

        // 4d. Arrow endpoint handles — re-anchor the tail / redirect the tip.
        if let start = arrowStartHandleCenter(for: annotation) {
            drawHandleDot(
                at: start,
                size: EditCanvasView.endpointHandleSize,
                fill: NSColor.white.withAlphaComponent(0.95),
                stroke: accentGreen,
                in: context
            )
        }
        if let end = arrowEndHandleCenter(for: annotation) {
            drawHandleDot(
                at: end,
                size: EditCanvasView.endpointHandleSize,
                fill: NSColor.white.withAlphaComponent(0.95),
                stroke: accentGreen,
                in: context
            )
        }

        // 5. Delete button (always).
        let deleteRect = deleteButtonRect(for: annotation)
        drawActionButton(
            in: deleteRect,
            symbolName: "xmark",
            symbolPointSize: 9,
            in: context
        )

        // 6. Edit (pencil) button — text only.
        if let editRect = editButtonRect(for: annotation) {
            drawActionButton(
                in: editRect,
                symbolName: "pencil",
                symbolPointSize: 10,
                in: context
            )
        }

        // 7. Number stepper — small +/- buttons under the badge so the
        // user can re-number a sequence badge without re-creating it.
        if let number = annotation as? NumberAnnotation,
           let decRect = numberStepButtonRect(for: annotation, increment: false),
           let incRect = numberStepButtonRect(for: annotation, increment: true) {
            drawActionButton(
                in: decRect,
                symbolName: "minus",
                symbolPointSize: 9,
                enabled: number.number > 1,
                in: context
            )
            drawActionButton(
                in: incRect,
                symbolName: "plus",
                symbolPointSize: 9,
                in: context
            )
        }

        // 8. Magnifier zoom stepper — small +/- buttons under the lens so
        // the user can tune the sampled region without re-creating it.
        if let magnifier = annotation as? MagnifierAnnotation,
           let decRect = magnifierZoomButtonRect(for: annotation, increment: false),
           let incRect = magnifierZoomButtonRect(for: annotation, increment: true) {
            drawActionButton(
                in: decRect,
                symbolName: "minus",
                symbolPointSize: 9,
                enabled: magnifier.zoom > MagnifierAnnotation.minZoom,
                in: context
            )
            drawActionButton(
                in: incRect,
                symbolName: "plus",
                symbolPointSize: 9,
                enabled: magnifier.zoom < MagnifierAnnotation.maxZoom,
                in: context
            )
        }
    }

    func drawHandleDot(
        at center: NSPoint,
        size: CGFloat,
        fill: NSColor,
        stroke: NSColor,
        in context: CGContext
    ) {
        let rect = NSRect(
            x: center.x - size / 2,
            y: center.y - size / 2,
            width: size,
            height: size
        )
        context.setFillColor(fill.cgColor)
        context.fillEllipse(in: rect)
        context.setStrokeColor(stroke.cgColor)
        context.setLineWidth(1.5)
        context.strokeEllipse(in: rect.insetBy(dx: 0.75, dy: 0.75))
    }

    /// Draw an SF Symbol tinted white, centered at `center`. Used for the
    /// rotate / delete / edit glyphs on the action buttons. `alpha` dims the
    /// glyph for disabled buttons (e.g. "−" when the badge is already at 1).
    func drawSymbolGlyph(
        _ symbolName: String,
        at center: NSPoint,
        pointSize: CGFloat,
        alpha: CGFloat = 1,
        in context: CGContext
    ) {
        let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .bold)
        guard let img = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: nil
        )?.withSymbolConfiguration(cfg) else { return }

        let tinted = NSImage(size: img.size, flipped: false) { rect in
            img.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            NSColor.white.set()
            rect.fill(using: .sourceAtop)
            return true
        }

        let drawRect = NSRect(
            x: center.x - tinted.size.width / 2,
            y: center.y - tinted.size.height / 2,
            width: tinted.size.width,
            height: tinted.size.height
        )
        NSGraphicsContext.saveGraphicsState()
        tinted.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: alpha)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// Round dark button with an accent ring and a centered SF symbol —
    /// used for delete / edit / number-stepper actions in adjust mode.
    /// `enabled: false` dims the whole button for a no-op state.
    func drawActionButton(
        in rect: NSRect,
        symbolName: String,
        symbolPointSize: CGFloat,
        enabled: Bool = true,
        in context: CGContext
    ) {
        let alpha: CGFloat = enabled ? 1 : 0.4
        drawHandleDot(
            at: NSPoint(x: rect.midX, y: rect.midY),
            size: rect.width,
            fill: NSColor(white: 0.12, alpha: 0.94 * alpha),
            stroke: accentGreen.withAlphaComponent(alpha),
            in: context
        )
        drawSymbolGlyph(
            symbolName,
            at: NSPoint(x: rect.midX, y: rect.midY),
            pointSize: symbolPointSize,
            alpha: alpha,
            in: context
        )
    }

    enum SelectionAction {
        case delete, edit
        case incrementNumber, decrementNumber
        case zoomInMagnifier, zoomOutMagnifier
    }

    /// Top-right action buttons (delete, edit) — clicked, not dragged.
    func hitTestSelectionAction(at point: NSPoint) -> SelectionAction? {
        guard
            selectedIndexes.count == 1,
            let idx = selectedIndex,
            idx < annotations.count
        else { return nil }
        let annotation = annotations[idx]

        if deleteButtonRect(for: annotation).contains(point) {
            return .delete
        }
        if let editRect = editButtonRect(for: annotation), editRect.contains(point) {
            return .edit
        }
        if let decRect = numberStepButtonRect(for: annotation, increment: false),
           decRect.contains(point) {
            return .decrementNumber
        }
        if let incRect = numberStepButtonRect(for: annotation, increment: true),
           incRect.contains(point) {
            return .incrementNumber
        }
        if let decRect = magnifierZoomButtonRect(for: annotation, increment: false),
           decRect.contains(point) {
            return .zoomOutMagnifier
        }
        if let incRect = magnifierZoomButtonRect(for: annotation, increment: true),
           incRect.contains(point) {
            return .zoomInMagnifier
        }
        return nil
    }

    /// True for annotations that expose the eight-grip resize chrome.
    func isResizable(_ annotation: Annotation) -> Bool {
        annotation is RectAnnotation
            || annotation is EllipseAnnotation
            || annotation is SpotlightAnnotation
            || annotation is MosaicAnnotation
            || annotation is MagnifierAnnotation
            || annotation is ImageAnnotation
            || annotation is EmojiAnnotation
    }

    func resizeHandlePoint(_ anchor: ResizeAnchor, for annotation: Annotation) -> NSPoint {
        rotated(anchor.point(in: annotation.boundingRect), for: annotation)
    }
}

#endif
