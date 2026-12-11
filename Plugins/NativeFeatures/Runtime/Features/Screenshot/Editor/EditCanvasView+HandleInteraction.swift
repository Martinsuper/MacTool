#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 EditCanvasView 主体拆出的扩展（结构性拆分）。
import AppKit

extension EditCanvasView {
    func hitTestSelectionHandle(at point: NSPoint) -> HandleDragKind? {
        guard
            selectedIndexes.count == 1,
            let idx = selectedIndex,
            idx < annotations.count
        else { return nil }
        let annotation = annotations[idx]

        if let source = magnifierSourceHandleCenter(for: annotation) {
            let r = EditCanvasView.magnifierSourceHandleSize / 2 + 5
            if hypot(point.x - source.x, point.y - source.y) <= r {
                return .magnifierSource
            }
        }

        // Resize grips — checked before body drags so a corner grip wins on
        // the same pixels.
        if isResizable(annotation) {
            let r = EditCanvasView.resizeHandleSize / 2 + 4
            for anchor in ResizeAnchor.allCases {
                let c = resizeHandlePoint(anchor, for: annotation)
                if hypot(point.x - c.x, point.y - c.y) <= r {
                    return .resize(anchor)
                }
            }
        }

        if annotation.supportsRotation {
            let handleCenter = rotationHandleCenter(for: annotation)
            let r = EditCanvasView.rotateHandleSize / 2 + 2
            if hypot(point.x - handleCenter.x, point.y - handleCenter.y) <= r {
                return .rotate
            }
        }

        // Tip handle wins over curve when both apply (numbered badges with
        // a short shaft) — the arrowhead is the more visually salient grab
        // target.
        if let tip = tipHandleCenter(for: annotation) {
            let r = EditCanvasView.tipHandleSize / 2 + 4
            if hypot(point.x - tip.x, point.y - tip.y) <= r {
                return .tip
            }
        }

        if let tip = textCalloutHandleCenter(for: annotation) {
            let r = EditCanvasView.textCalloutHandleSize / 2 + 4
            if hypot(point.x - tip.x, point.y - tip.y) <= r {
                return .textCalloutTip
            }
        }
        if let tip = secondTextCalloutHandleCenter(for: annotation) {
            let r = EditCanvasView.textCalloutHandleSize / 2 + 4
            if hypot(point.x - tip.x, point.y - tip.y) <= r {
                return .secondTextCalloutTip
            }
        }

        // Arrow endpoint handles — checked before the curve handle so the
        // user can grab the tip even if it visually overlaps another handle.
        if let end = arrowEndHandleCenter(for: annotation) {
            let r = EditCanvasView.endpointHandleSize / 2 + 4
            if hypot(point.x - end.x, point.y - end.y) <= r {
                return .arrowEnd
            }
        }
        if let start = arrowStartHandleCenter(for: annotation) {
            let r = EditCanvasView.endpointHandleSize / 2 + 4
            if hypot(point.x - start.x, point.y - start.y) <= r {
                return .arrowStart
            }
        }

        if let cp = curveHandleCenter(for: annotation) {
            let r = EditCanvasView.curveHandleSize / 2 + 4
            if hypot(point.x - cp.x, point.y - cp.y) <= r {
                return .curve
            }
        }

        return nil
    }

    func clampedToCanvas(_ point: NSPoint) -> NSPoint {
        NSPoint(
            x: min(max(point.x, bounds.minX), bounds.maxX),
            y: min(max(point.y, bounds.minY), bounds.maxY)
        )
    }

// swiftlint:disable:next cyclomatic_complexity function_body_length
    func applyHandleDrag(state: HandleDragState, currentMouse: NSPoint) {
        guard state.index < annotations.count else { return }

        switch state.kind {
        case .rotate:
            let original = state.original
            let center = NSPoint(
                x: original.boundingRect.midX,
                y: original.boundingRect.midY
            )
            let currentAngle = atan2(currentMouse.y - center.y, currentMouse.x - center.x)
            var newRotation = state.startRotation + (currentAngle - state.startAngle)
            // Shift snaps to 15° increments for predictable angles.
            if NSEvent.modifierFlags.contains(.shift) {
                let step = CGFloat.pi / 12
                newRotation = (newRotation / step).rounded() * step
            }
            annotations[state.index] = original.withRotation(newRotation)

        case .curve:
            // Snap back to a straight shaft when the handle is dragged near
            // the geometric midpoint, so the user can undo a curve without
            // having to land precisely on the original mid pixel.
            if let arrow = state.original as? ArrowAnnotation {
                let mid = arrow.defaultCurveMid
                if hypot(currentMouse.x - mid.x, currentMouse.y - mid.y) < 4 {
                    annotations[state.index] = arrow.withControlPoint(nil)
                } else {
                    annotations[state.index] = arrow.withControlPoint(currentMouse)
                }
            } else if let number = state.original as? NumberAnnotation,
                      let mid = number.defaultCurveMid {
                if hypot(currentMouse.x - mid.x, currentMouse.y - mid.y) < 4 {
                    annotations[state.index] = number.withControlPoint(nil)
                } else {
                    annotations[state.index] = number.withControlPoint(currentMouse)
                }
            }

        case .tip:
            guard let number = state.original as? NumberAnnotation else { return }
            // Snap to "no arrow" when the tip is dragged back inside the
            // badge so the user can ditch the arrow without precisely
            // landing on the badge center.
            let dist = hypot(currentMouse.x - number.center.x, currentMouse.y - number.center.y)
            if dist < number.arrowMinDistance {
                annotations[state.index] = number.withTip(nil)
            } else {
                annotations[state.index] = number.withTip(currentMouse)
            }

        case .textCalloutTip:
            guard let text = state.original as? TextAnnotation, text.hasCallout else { return }
            let point = text.unrotate(currentMouse)
            if text.calloutBodyRect.insetBy(dx: -2, dy: -2).contains(point) {
                annotations[state.index] = text.withCalloutTip(nil)
                break
            }
            let anchor = text.calloutAnchorPoint(for: point)
            let dist = hypot(point.x - anchor.x, point.y - anchor.y)
            if dist <= TextAnnotation.calloutArrowMinDistance {
                annotations[state.index] = text.withCalloutTip(nil)
            } else {
                annotations[state.index] = text.withCalloutTip(point)
            }

        case .secondTextCalloutTip:
            guard let text = state.original as? TextAnnotation, text.hasCallout else { return }
            let point = text.unrotate(currentMouse)
            if text.calloutBodyRect.insetBy(dx: -2, dy: -2).contains(point) {
                annotations[state.index] = text.withSecondCalloutTip(nil)
                break
            }
            let anchor = text.calloutAnchorPoint(for: point)
            let dist = hypot(point.x - anchor.x, point.y - anchor.y)
            if dist <= TextAnnotation.calloutArrowMinDistance {
                annotations[state.index] = text.withSecondCalloutTip(nil)
            } else {
                annotations[state.index] = text.withSecondCalloutTip(point)
            }

        case .magnifierSource:
            guard let magnifier = state.original as? MagnifierAnnotation else { return }
            let point = clampedToCanvas(currentMouse)
            let dist = hypot(point.x - magnifier.center.x, point.y - magnifier.center.y)
            let source = dist < MagnifierAnnotation.sourceResetDistance ? nil : point
            annotations[state.index] = magnifier.withSourceCenter(source)

        case .arrowStart:
            if let arrow = state.original as? ArrowAnnotation {
                let newStart = constrainedEndpoint(
                    currentMouse,
                    fixedPoint: arrow.endPoint
                )
                annotations[state.index] = arrow.withStartPoint(newStart)
            } else if let line = state.original as? LineAnnotation {
                let newStart = constrainedEndpoint(
                    currentMouse,
                    fixedPoint: line.endPoint
                )
                annotations[state.index] = line.withStartPoint(newStart)
            }

        case .arrowEnd:
            if let arrow = state.original as? ArrowAnnotation {
                let newEnd = constrainedEndpoint(
                    currentMouse,
                    fixedPoint: arrow.startPoint
                )
                annotations[state.index] = arrow.withEndPoint(newEnd)
            } else if let line = state.original as? LineAnnotation {
                let newEnd = constrainedEndpoint(
                    currentMouse,
                    fixedPoint: line.startPoint
                )
                annotations[state.index] = line.withEndPoint(newEnd)
            }

        case .resize(let anchor):
            let shiftIsDown = NSEvent.modifierFlags
                .intersection(.deviceIndependentFlagsMask)
                .contains(.shift)
            if let magnifier = state.original as? MagnifierAnnotation {
                // Circular lens — keep the center pinned and set the radius
                // to the cursor's distance from it. Every grip behaves the
                // same; it's the natural gesture for a circle.
                let r = hypot(
                    currentMouse.x - magnifier.center.x,
                    currentMouse.y - magnifier.center.y
                )
                guard r >= MagnifierAnnotation.minRadius else { return }
                annotations[state.index] = magnifier.withRadius(r)
            } else if let spotlight = state.original as? SpotlightAnnotation {
                let newRect = resizedRect(
                    from: spotlight.rect,
                    anchor: anchor,
                    currentMouse: currentMouse,
                    minimumSize: 4
                )
                guard newRect.width >= 4, newRect.height >= 4 else { return }
                annotations[state.index] = spotlight.withRect(newRect)
            } else if let mosaic = state.original as? MosaicAnnotation {
                // Move only the edge(s) this grip owns; the opposite edge(s)
                // stay pinned. min/abs keep the rect valid if the user drags a
                // grip past its opposite side.
                let newRect = resizedRect(
                    from: mosaic.rect,
                    anchor: anchor,
                    currentMouse: currentMouse,
                    minimumSize: 4,
                    constraint: shiftIsDown ? .preserveAspectRatio : .none
                )
                guard newRect.width >= 4, newRect.height >= 4 else { return }
                // Reapply the effect to the untouched base image so the mosaic
                // always covers whatever content the new rect frames (rather
                // than stretching the old pixels).
                guard
                    let baseImage = resolveBaseImageForEditing(),
                    let region = MosaicTool.createMosaicRegion(
                        rect: newRect,
                        imageSize: bounds.size,
                        baseImage: baseImage,
                        blockSize: mosaic.blockSize,
                        style: mosaic.style,
                        blurRadius: mosaic.blurRadius
                    )
                else { return }
                annotations[state.index] = MosaicAnnotation(
                    rect: region.rect,
                    pixelatedImage: region.pixelatedImage,
                    blockSize: mosaic.blockSize,
                    style: mosaic.style,
                    blurRadius: mosaic.blurRadius
                )
            } else if let rect = state.original as? RectAnnotation {
                let newRect = resizedRotatedRect(
                    from: rect.rect,
                    rotation: rect.rotation,
                    anchor: anchor,
                    currentMouse: currentMouse,
                    minimumSize: 4,
                    constraint: shiftIsDown ? .square : .none
                )
                guard newRect.width >= 4, newRect.height >= 4 else { return }
                annotations[state.index] = RectAnnotation(
                    rect: newRect,
                    color: rect.color,
                    lineWidth: rect.lineWidth,
                    fillMode: rect.fillMode,
                    strokeStyle: rect.strokeStyle,
                    roughStyle: rect.roughStyle.tuned(for: newRect, lineWidth: rect.lineWidth),
                    rotation: rect.rotation
                )
            } else if let ellipse = state.original as? EllipseAnnotation {
                let newRect = resizedRotatedRect(
                    from: ellipse.rect,
                    rotation: ellipse.rotation,
                    anchor: anchor,
                    currentMouse: currentMouse,
                    minimumSize: 4,
                    constraint: shiftIsDown ? .square : .none
                )
                guard newRect.width >= 4, newRect.height >= 4 else { return }
                annotations[state.index] = EllipseAnnotation(
                    rect: newRect,
                    color: ellipse.color,
                    lineWidth: ellipse.lineWidth,
                    fillMode: ellipse.fillMode,
                    strokeStyle: ellipse.strokeStyle,
                    roughStyle: ellipse.roughStyle.tuned(for: newRect, lineWidth: ellipse.lineWidth),
                    rotation: ellipse.rotation
                )
            } else if let image = state.original as? ImageAnnotation {
                let newRect = resizedRotatedRect(
                    from: image.rect,
                    rotation: image.rotation,
                    anchor: anchor,
                    currentMouse: currentMouse,
                    minimumSize: 12,
                    constraint: shiftIsDown ? .preserveAspectRatio : .none
                )
                guard newRect.width >= 12, newRect.height >= 12 else { return }
                annotations[state.index] = image.withRect(newRect)
            } else if let emoji = state.original as? EmojiAnnotation {
                let newRect = resizedRotatedRect(
                    from: emoji.rect,
                    rotation: emoji.rotation,
                    anchor: anchor,
                    currentMouse: currentMouse,
                    minimumSize: 12,
                    constraint: shiftIsDown ? .square : .none
                )
                guard newRect.width >= 12, newRect.height >= 12 else { return }
                annotations[state.index] = emoji.withRect(newRect)
            }
        }

        needsDisplay = true
    }

    func resizedRect(
        from original: NSRect,
        anchor: ResizeAnchor,
        currentMouse: NSPoint,
        minimumSize: CGFloat,
        constraint: ResizeConstraint = .none
    ) -> NSRect {
        if constraint != .none {
            return resizedRotatedRect(
                from: original,
                rotation: 0,
                anchor: anchor,
                currentMouse: currentMouse,
                minimumSize: minimumSize,
                constraint: constraint
            )
        }

        var minX = original.minX
        var maxX = original.maxX
        var minY = original.minY
        var maxY = original.maxY

        if anchor.movesMinX { minX = currentMouse.x }
        if anchor.movesMaxX { maxX = currentMouse.x }
        if anchor.movesMinY { minY = currentMouse.y }
        if anchor.movesMaxY { maxY = currentMouse.y }

        let width = abs(maxX - minX)
        let height = abs(maxY - minY)
        guard width >= minimumSize, height >= minimumSize else {
            return original
        }

        return NSRect(
            x: min(minX, maxX),
            y: min(minY, maxY),
            width: width,
            height: height
        )
    }

    func resizedRotatedRect(
        from original: NSRect,
        rotation: CGFloat,
        anchor: ResizeAnchor,
        currentMouse: NSPoint,
        minimumSize: CGFloat,
        constraint: ResizeConstraint = .none
    ) -> NSRect {
        let originalHalfWidth = original.width / 2
        let originalHalfHeight = original.height / 2
        let originalCenter = NSPoint(x: original.midX, y: original.midY)
        guard original.width > 0, original.height > 0 else { return original }

        let xSign: CGFloat? = anchor.movesMinX ? -1 : (anchor.movesMaxX ? 1 : nil)
        let ySign: CGFloat? = anchor.movesMinY ? -1 : (anchor.movesMaxY ? 1 : nil)

        let fixedLocal = NSPoint(
            x: xSign.map { -$0 * originalHalfWidth } ?? 0,
            y: ySign.map { -$0 * originalHalfHeight } ?? 0
        )
        let fixedWorld = point(originalCenter, adding: rotatedVector(fixedLocal, by: rotation))
        let deltaLocal = unrotatedVector(delta(from: fixedWorld, to: currentMouse), by: rotation)

        // Keep dimensions signed until the center is placed so handles can
        // cross over the fixed edge; the returned NSRect stays normalized.
        let proposedWidth = xSign.map { $0 * deltaLocal.x } ?? original.width
        let proposedHeight = ySign.map { $0 * deltaLocal.y } ?? original.height
        var signedWidth = proposedWidth
        var signedHeight = proposedHeight

        func direction(for value: CGFloat) -> CGFloat {
            value < 0 ? -1 : 1
        }

        if constraint == .preserveAspectRatio, xSign != nil || ySign != nil {
            let scale: CGFloat
            switch (xSign, ySign) {
            case (.some, .some):
                let denominator = original.width * original.width + original.height * original.height
                scale = denominator > 0
                    ? (original.width * abs(proposedWidth) + original.height * abs(proposedHeight)) / denominator
                    : 1
            case (.some, .none):
                scale = abs(proposedWidth) / original.width
            case (.none, .some):
                scale = abs(proposedHeight) / original.height
            case (.none, .none):
                scale = 1
            }
            guard scale.isFinite else { return original }
            signedWidth = (xSign == nil ? 1 : direction(for: proposedWidth)) * original.width * scale
            signedHeight = (ySign == nil ? 1 : direction(for: proposedHeight)) * original.height * scale
        } else if constraint == .square, xSign != nil || ySign != nil {
            let side: CGFloat
            switch (xSign, ySign) {
            case (.some, .some):
                side = max(abs(proposedWidth), abs(proposedHeight))
            case (.some, .none):
                side = abs(proposedWidth)
            case (.none, .some):
                side = abs(proposedHeight)
            case (.none, .none):
                side = min(original.width, original.height)
            }
            guard side.isFinite else { return original }
            signedWidth = (xSign == nil ? 1 : direction(for: proposedWidth)) * side
            signedHeight = (ySign == nil ? 1 : direction(for: proposedHeight)) * side
        }

        let halfWidth = abs(signedWidth) / 2
        let halfHeight = abs(signedHeight) / 2
        let centerLocal = NSPoint(
            x: xSign.map { $0 * signedWidth / 2 } ?? 0,
            y: ySign.map { $0 * signedHeight / 2 } ?? 0
        )
        let center = point(fixedWorld, adding: rotatedVector(centerLocal, by: rotation))
        return NSRect(
            x: center.x - halfWidth,
            y: center.y - halfHeight,
            width: halfWidth * 2,
            height: halfHeight * 2
        )
    }

    func constrainedEndpoint(
        _ currentMouse: NSPoint,
        fixedPoint: NSPoint
    ) -> NSPoint {
        guard NSEvent.modifierFlags
                  .intersection(.deviceIndependentFlagsMask)
                  .contains(.shift)
        else { return currentMouse }
        return axisLockedEnd(from: fixedPoint, to: currentMouse)
    }

    func rotatedVector(_ vector: NSPoint, by rotation: CGFloat) -> NSPoint {
        let cosR = cos(rotation)
        let sinR = sin(rotation)
        return NSPoint(
            x: vector.x * cosR - vector.y * sinR,
            y: vector.x * sinR + vector.y * cosR
        )
    }

    func unrotatedVector(_ vector: NSPoint, by rotation: CGFloat) -> NSPoint {
        rotatedVector(vector, by: -rotation)
    }

    func point(_ point: NSPoint, adding vector: NSPoint) -> NSPoint {
        NSPoint(x: point.x + vector.x, y: point.y + vector.y)
    }

    func delta(from start: NSPoint, to end: NSPoint) -> NSPoint {
        NSPoint(x: end.x - start.x, y: end.y - start.y)
    }

    // MARK: - Cursor

    /// Cursor shown while the magnifier tool is active and the pointer is
    /// over empty canvas — a loupe glyph with a dark halo so it reads on any
    /// background. The hotspot is the lens center, where a drag drops the
    /// lens. The drawing handler is resolution-independent, so the cursor
    /// stays crisp on Retina displays.
    static let magnifierCursor: NSCursor = {
        let size: CGFloat = 28
        let lensCenter = NSPoint(x: 11, y: 17)
        let lensRadius: CGFloat = 7

        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
            let lens = NSBezierPath(ovalIn: NSRect(
                x: lensCenter.x - lensRadius,
                y: lensCenter.y - lensRadius,
                width: lensRadius * 2,
                height: lensRadius * 2
            ))

            // Handle — from the lens's lower-right edge toward the corner.
            let diag = CGFloat(2).squareRoot() / 2
            let handleStart = NSPoint(
                x: lensCenter.x + lensRadius * diag,
                y: lensCenter.y - lensRadius * diag
            )
            let handle = NSBezierPath()
            handle.lineCapStyle = .round
            handle.move(to: handleStart)
            handle.line(to: NSPoint(x: handleStart.x + 7.5, y: handleStart.y - 7.5))

            // "+" inside the lens, echoing the toolbar icon.
            let arm: CGFloat = 3.4
            let plus = NSBezierPath()
            plus.lineCapStyle = .round
            plus.move(to: NSPoint(x: lensCenter.x - arm, y: lensCenter.y))
            plus.line(to: NSPoint(x: lensCenter.x + arm, y: lensCenter.y))
            plus.move(to: NSPoint(x: lensCenter.x, y: lensCenter.y - arm))
            plus.line(to: NSPoint(x: lensCenter.x, y: lensCenter.y + arm))

            // Dark halo pass — fatter strokes underneath for contrast.
            NSColor.black.withAlphaComponent(0.55).setStroke()
            lens.lineWidth = 5; lens.stroke()
            handle.lineWidth = 7; handle.stroke()
            plus.lineWidth = 4; plus.stroke()

            // White body pass.
            NSColor.white.setStroke()
            lens.lineWidth = 2; lens.stroke()
            handle.lineWidth = 3.5; handle.stroke()
            plus.lineWidth = 1.8; plus.stroke()
            return true
        }
        return NSCursor(
            image: image,
            hotSpot: NSPoint(x: lensCenter.x, y: size - lensCenter.y)
        )
    }()

    static let eraserCursor: NSCursor = {
        let size: CGFloat = 28
        let center = NSPoint(x: 14, y: 14)

        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
            let transform = NSAffineTransform()
            transform.translateX(by: center.x, yBy: center.y)
            transform.rotate(byDegrees: -35)
            transform.translateX(by: -center.x, yBy: -center.y)

            NSGraphicsContext.saveGraphicsState()
            transform.concat()

            let bodyRect = NSRect(x: 7, y: 9, width: 16, height: 10)
            let body = NSBezierPath(roundedRect: bodyRect, xRadius: 3, yRadius: 3)

            NSColor.black.withAlphaComponent(0.55).setStroke()
            body.lineWidth = 5
            body.stroke()

            NSColor.white.setFill()
            body.fill()

            NSColor.systemRed.withAlphaComponent(0.95).setFill()
            NSBezierPath(roundedRect: NSRect(x: 7, y: 9, width: 7, height: 10), xRadius: 3, yRadius: 3).fill()

            let divider = NSBezierPath()
            divider.move(to: NSPoint(x: 14, y: 10))
            divider.line(to: NSPoint(x: 14, y: 18))
            NSColor.black.withAlphaComponent(0.28).setStroke()
            divider.lineWidth = 1
            divider.stroke()

            NSColor.white.withAlphaComponent(0.95).setStroke()
            body.lineWidth = 1.5
            body.stroke()

            NSGraphicsContext.restoreGraphicsState()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: center.x, y: size - center.y))
    }()

    static let plusCursor: NSCursor = {
        let size: CGFloat = 28
        let center = NSPoint(x: 14, y: 14)

        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
            let plus = NSBezierPath()
            plus.lineCapStyle = .round
            plus.move(to: NSPoint(x: center.x - 8, y: center.y))
            plus.line(to: NSPoint(x: center.x + 8, y: center.y))
            plus.move(to: NSPoint(x: center.x, y: center.y - 8))
            plus.line(to: NSPoint(x: center.x, y: center.y + 8))

            NSColor.black.withAlphaComponent(0.55).setStroke()
            plus.lineWidth = 5
            plus.stroke()

            NSColor.white.setStroke()
            plus.lineWidth = 2.5
            plus.stroke()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: center.x, y: size - center.y))
    }()

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        updateHoverHighlight(at: point)
        updateEmojiPreview(at: point)
        updateMarkerPreview(at: point)
        updateCursor(at: point)
    }

    override func mouseEntered(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        updateHoverHighlight(at: point)
        updateEmojiPreview(at: point)
        updateMarkerPreview(at: point)
        updateCursor(at: point)
    }

    override func mouseExited(with event: NSEvent) {
        setHoveredAnnotationIndex(nil)
        if emojiPreviewPoint != nil {
            emojiPreviewPoint = nil
            needsDisplay = true
        }
        updateMarkerPreview(at: nil)
        let point = convert(event.locationInWindow, from: nil)
        if hostSelectionView?.setResizeCursorIfNeeded(at: point, from: self) != true {
            // Let whatever's underneath manage its own cursor.
            NSCursor.arrow.set()
        }
    }

    func updateEmojiPreview(at point: NSPoint) {
        guard activeTool == .emoji, currentEmoji != nil else {
            if emojiPreviewPoint != nil {
                emojiPreviewPoint = nil
                needsDisplay = true
            }
            return
        }
        guard bounds.contains(point) else { return }
        if emojiPreviewPoint != point {
            emojiPreviewPoint = point
            needsDisplay = true
        }
    }

    // MARK: - Marker footprint indicator

    /// Indicator line weight. Drawn on the canvas, not as an `NSCursor`, so it
    /// is immune to the system "pointer size" setting
    /// (`com.apple.universalaccess mouseDriverCursorSize`) that scales cursor
    /// images and would otherwise break the footprint's 1:1 match.
    static let markerIndicatorStrokeWidth: CGFloat = 1
    /// Maximum indicator width. A thinner brush caps the width at its own
    /// height so the capsule never claims more reach than the brush has.
    static let markerIndicatorMaxWidth: CGFloat = 8

    /// Outer footprint of the indicator for a given brush width: exactly the
    /// band the next stroke would paint, vertically.
    func markerIndicatorRect(centeredAt point: NSPoint, lineWidth: CGFloat) -> NSRect {
        let brushHeight = lineWidth * MarkerAnnotation.brushScale
        let width = min(EditCanvasView.markerIndicatorMaxWidth, brushHeight)
        return NSRect(
            x: point.x - width / 2,
            y: point.y - brushHeight / 2,
            width: width,
            height: brushHeight
        )
    }

    /// Invalidate just the indicator's footprint plus room for the glow, so a
    /// mouse move never repaints the whole canvas.
    func invalidateMarkerPreview(at point: NSPoint?, forLineWidth lineWidth: CGFloat) {
        guard let point else { return }
        let outset = EditCanvasView.markerIndicatorStrokeWidth + 1
        setNeedsDisplay(markerIndicatorRect(centeredAt: point, lineWidth: lineWidth)
            .insetBy(dx: -outset, dy: -outset))
    }

    /// Move (or clear, with `nil`) the indicator, repainting only the union of
    /// the old and new footprints.
    func updateMarkerPreview(at point: NSPoint?) {
        var next = point
        if activeTool != .marker { next = nil }
        if let p = next, !bounds.contains(p) { next = nil }
        if dragState != nil || handleDragState != nil || activeTextField != nil {
            next = nil
        }
        // An ongoing stroke can cross existing marks. Before drawing starts,
        // those same marks and their controls take priority over the brush.
        if let p = next, currentMarkerPoints == nil,
           hitTestSelectionAction(at: p) != nil
            || hitTestSelectionHandle(at: p) != nil
            || hitTestAnnotation(at: p) != nil {
            next = nil
        }
        guard next != markerPreviewPoint else { return }
        let previous = markerPreviewPoint
        markerPreviewPoint = next
        invalidateMarkerPreview(at: previous, forLineWidth: currentMarkerLineWidth)
        invalidateMarkerPreview(at: next, forLineWidth: currentMarkerLineWidth)
    }

    /// Screen-only hover affordance: a hollow capsule whose height equals the
    /// brush height, so the user can line the brush up with a row of text.
    /// Interior stays transparent; the content underneath must stay readable.
    func drawMarkerPreview() {
        guard activeTool == .marker, let markerPreviewPoint else { return }
        let stroke = EditCanvasView.markerIndicatorStrokeWidth
        let outer = markerIndicatorRect(centeredAt: markerPreviewPoint, lineWidth: currentMarkerLineWidth)
        // Strokes are centred on the path, so inset by half the stroke width:
        // the outline's OUTER edge then coincides with the brush footprint.
        let rect = outer.insetBy(dx: stroke / 2, dy: stroke / 2)
        guard rect.width > 0, rect.height > 0 else { return }
        let radius = min(rect.width / 2, rect.height / 2)
        let capsule = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        // Faint white glow keeps the hairline legible over dark content
        // without thickening the line itself. No fill: see-through interior.
        NSColor.white.withAlphaComponent(0.55).setStroke()
        capsule.lineWidth = stroke * 2
        capsule.stroke()
        NSColor(white: 0.30, alpha: 0.6).setStroke()
        capsule.lineWidth = stroke
        capsule.stroke()
    }

    func updateCursor(at point: NSPoint) {
        // The outer screenshot frame stays resizable while an annotation tool
        // owns canvas tracking events. Preserve its eight directional cursors
        // before considering annotation-specific hover affordances.
        if hostSelectionView?.setResizeCursorIfNeeded(at: point, from: self) == true {
            if currentMarkerPoints == nil {
                updateMarkerPreview(at: nil)
            }
            return
        }
        // Don't fight the text field's I-beam while editing.
        if activeTextField != nil { return }
        if activeTool == .eraser {
            EditCanvasView.eraserCursor.set()
            return
        }
        // Action buttons on the selection chrome: pointing finger.
        if hitTestSelectionAction(at: point) != nil {
            NSCursor.pointingHand.set()
            return
        }
        // Drag handles (rotate / curve / number tip / magnifier source /
        // resize): resize grips get a directional cursor; the rest get an
        // open hand.
        if let kind = hitTestSelectionHandle(at: point) {
            if case .resize(let anchor) = kind {
                switch anchor {
                case .topLeft: ResizeHandleCursor.setFrameResizeCursor(for: .topLeft)
                case .top: ResizeHandleCursor.setFrameResizeCursor(for: .top)
                case .topRight: ResizeHandleCursor.setFrameResizeCursor(for: .topRight)
                case .right: ResizeHandleCursor.setFrameResizeCursor(for: .right)
                case .bottomRight: ResizeHandleCursor.setFrameResizeCursor(for: .bottomRight)
                case .bottom: ResizeHandleCursor.setFrameResizeCursor(for: .bottom)
                case .bottomLeft: ResizeHandleCursor.setFrameResizeCursor(for: .bottomLeft)
                case .left: ResizeHandleCursor.setFrameResizeCursor(for: .left)
                }
            } else {
                NSCursor.openHand.set()
            }
            return
        }
        // Hovering over any draggable mark: open hand so the user knows it
        // can be picked up regardless of the active tool.
        if hitTestAnnotation(at: point) != nil {
            NSCursor.openHand.set()
            return
        }
        if activeTool == .emoji, currentEmoji != nil {
            EditCanvasView.plusCursor.set()
            return
        }
        // Magnifier tool over empty canvas: a loupe cursor signals that a
        // drag here drops a lens.
        if activeTool == .magnifier {
            EditCanvasView.magnifierCursor.set()
            return
        }
        NSCursor.arrow.set()
    }

    /// Convert the global mouse location into view coords and refresh the
    /// cursor. Used after operations that change what's draggable (undo,
    /// commit, tool change) so the cursor doesn't lie until the next move.
    func refreshCursorAtCurrentLocation() {
        guard let window else {
            updateMarkerPreview(at: nil)
            return
        }
        let mouseInScreen = NSEvent.mouseLocation
        let mouseInWindow = window.convertPoint(fromScreen: mouseInScreen)
        let local = convert(mouseInWindow, from: nil)
        updateMarkerPreview(at: local)
        guard bounds.contains(local) else {
            setHoveredAnnotationIndex(nil)
            return
        }
        updateHoverHighlight(at: local)
        updateCursor(at: local)
    }

    override func keyDown(with event: NSEvent) {
        if undoFromKeyboard(for: event) {
            return
        }
        if redoFromKeyboard(for: event) {
            return
        }
        if handleAnnotationClipboardShortcutFromKeyboard(for: event) {
            return
        }
        if nudgeSelectedAnnotationFromKeyboard(for: event) {
            return
        }
        if deleteSelectedAnnotationFromKeyboard(for: event) {
            return
        }
        super.keyDown(with: event)
    }

    static func isUndoKey(_ event: NSEvent) -> Bool {
        EditorShortcutRegistry.eventMatches(event, action: .toolbar(.undo))
    }

    static func isRedoKey(_ event: NSEvent) -> Bool {
        EditorShortcutRegistry.eventMatches(event, action: .toolbar(.redo))
    }

    static func commandShortcutCharacter(for event: NSEvent) -> String? {
        let activeModifiers: NSEvent.ModifierFlags = [.command, .shift, .option, .control]
        let modifiers = event.modifierFlags.intersection(activeModifiers)
        guard modifiers == .command else { return nil }
        return event.charactersIgnoringModifiers?.lowercased()
    }

    static func isSelectionDeleteKey(_ event: NSEvent) -> Bool {
        let blockedModifiers: NSEvent.ModifierFlags = [.command, .control, .option]
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard modifiers.isDisjoint(with: blockedModifiers) else { return false }
        return event.keyCode == 51 || event.keyCode == 117
    }

    static func selectionNudgeDelta(for event: NSEvent) -> NSPoint? {
        let blockedModifiers: NSEvent.ModifierFlags = [.command, .control, .option]
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard modifiers.isDisjoint(with: blockedModifiers) else { return nil }

        let step: CGFloat = 1
        switch event.keyCode {
        case 123: return NSPoint(x: -step, y: 0) // Left Arrow
        case 124: return NSPoint(x: step, y: 0) // Right Arrow
        case 125: return NSPoint(x: 0, y: -step) // Down Arrow
        case 126: return NSPoint(x: 0, y: step) // Up Arrow
        default: return nil
        }
    }
}

#endif
