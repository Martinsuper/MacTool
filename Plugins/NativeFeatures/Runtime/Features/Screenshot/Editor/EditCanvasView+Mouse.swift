#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 EditCanvasView 主体拆出的扩展（结构性拆分）。
import AppKit

extension EditCanvasView {
    // MARK: - Selection adjustment (sub-toolbar driven)

    /// Capture the pre-mutation snapshot for an in-progress sub-toolbar
    /// adjustment (e.g. slider drag). No-op when nothing is selected, so
    /// idle slider clicks don't pollute the undo stack.
    func beginSelectionAdjustment() {
        guard selectedIndexes.count == 1 else { return }
        captureUndoForPending()
        selectionAdjustmentDirty = false
    }

    func commitSelectionAdjustment() {
        if selectionAdjustmentDirty {
            commitPendingUndo()
        } else {
            discardPendingUndo()
        }
        selectionAdjustmentDirty = false
    }

    /// Atomic mutation to the selected annotation — captures undo, applies
    /// the transform, redraws. Used by color taps and discrete size dots
    /// where there's no drag to batch.
    func mutateSelectedAnnotationAtomic(_ transform: (Annotation) -> Annotation) {
        guard selectedIndexes.count == 1, let idx = selectedIndex, idx < annotations.count else { return }
        let original = annotations[idx]
        let updated = transform(original)
        guard !annotationsEqualEnough(updated, original) else { return }
        recordUndo()
        annotations[idx] = updated
        syncNumberCounterAfterMutation(from: original, to: updated)
        needsDisplay = true
    }

    /// Live mutation during a slider drag — caller is responsible for
    /// `beginSelectionAdjustment` / `commitSelectionAdjustment` bookending.
    func mutateSelectedAnnotationLive(_ transform: (Annotation) -> Annotation) {
        guard selectedIndexes.count == 1, let idx = selectedIndex, idx < annotations.count else { return }
        let original = annotations[idx]
        let updated = transform(original)
        guard !annotationsEqualEnough(updated, original) else { return }
        annotations[idx] = updated
        syncNumberCounterAfterMutation(from: original, to: updated)
        selectionAdjustmentDirty = true
        needsDisplay = true
    }

    func mutateSelectedMosaicLive(style: MosaicStyle, blockSize: CGFloat, blurRadius: CGFloat) {
        guard let baseImage = resolveBaseImageForEditing() else { return }
        let imageSize = bounds.size
        mutateSelectedAnnotationLive { annotation in
            guard
                let mosaic = annotation as? MosaicAnnotation,
                mosaic.style != style || mosaic.blockSize != blockSize || mosaic.blurRadius != blurRadius,
                let region = MosaicTool.createMosaicRegion(
                    rect: mosaic.rect,
                    imageSize: imageSize,
                    baseImage: baseImage,
                    blockSize: blockSize,
                    style: style,
                    blurRadius: blurRadius
                )
            else {
                return annotation
            }
            return MosaicAnnotation(
                rect: region.rect,
                pixelatedImage: region.pixelatedImage,
                blockSize: blockSize,
                style: style,
                blurRadius: blurRadius
            )
        }
    }

    func syncNumberCounterAfterMutation(from original: Annotation, to updated: Annotation) {
        guard
            let oldNumber = original as? NumberAnnotation,
            let newNumber = updated as? NumberAnnotation,
            oldNumber.number != newNumber.number
        else { return }
        numberCounter = max(1, newNumber.number + 1)
    }

    func syncNumberCounterAfterAdding(_ annotation: Annotation) {
        guard let number = annotation as? NumberAnnotation else { return }
        numberCounter = max(numberCounter, number.number + 1)
    }

    func pasteOffset(forPasting annotations: [Annotation]) -> NSPoint {
        if let cursorPoint = currentMousePointInCanvas(), bounds.contains(cursorPoint) {
            let rect = combinedBoundingRect(for: annotations)
            return NSPoint(x: cursorPoint.x - rect.midX, y: cursorPoint.y - rect.midY)
        }
        return adjacentPasteOffsetKeepingAnnotationsVisible(annotations)
    }

    func currentMousePointInCanvas() -> NSPoint? {
        guard let window else { return nil }
        let mouseInScreen = NSEvent.mouseLocation
        let mouseInWindow = window.convertPoint(fromScreen: mouseInScreen)
        return convert(mouseInWindow, from: nil)
    }

    func adjacentPasteOffsetKeepingAnnotationsVisible(_ annotations: [Annotation]) -> NSPoint {
        let margin: CGFloat = 4
        var offset = Self.defaultPasteOffset
        let pastedRect = combinedBoundingRect(for: annotations.map { $0.translated(by: offset) })

        if pastedRect.maxX > bounds.maxX - margin {
            offset.x -= pastedRect.maxX - (bounds.maxX - margin)
        }
        if pastedRect.minX < bounds.minX + margin {
            offset.x += (bounds.minX + margin) - pastedRect.minX
        }
        if pastedRect.maxY > bounds.maxY - margin {
            offset.y -= pastedRect.maxY - (bounds.maxY - margin)
        }
        if pastedRect.minY < bounds.minY + margin {
            offset.y += (bounds.minY + margin) - pastedRect.minY
        }

        return offset
    }

    func combinedBoundingRect(for annotations: [Annotation]) -> NSRect {
        guard let first = annotations.first?.boundingRect else { return .zero }
        return annotations.dropFirst().reduce(first) { $0.union($1.boundingRect) }
    }

    func resetNumberCounterIfNumberAnnotationsAreGone() {
        if !annotations.contains(where: { $0 is NumberAnnotation }) {
            numberCounter = 1
        }
    }

    /// Cheap identity check — guards atomic mutations from registering a
    /// no-op undo entry when the user clicks the swatch that's already
    /// selected. Annotations are value types but compare via property
    /// snapshots since the protocol itself isn't Equatable.
    func annotationsEqualEnough(_ a: Annotation, _ b: Annotation) -> Bool {
        if let a = a as? TextAnnotation, let b = b as? TextAnnotation {
            return a.text == b.text && a.origin == b.origin
                && a.fontSize == b.fontSize && a.fontName == b.fontName
                && a.rotation == b.rotation
                && a.color == b.color && a.hasStroke == b.hasStroke
                && a.hasCallout == b.hasCallout
                && a.calloutTip == b.calloutTip
                && a.secondCalloutTip == b.secondCalloutTip
        }
        if let a = a as? PenAnnotation, let b = b as? PenAnnotation {
            return a.path === b.path && a.lineWidth == b.lineWidth
                && a.rotation == b.rotation && a.color == b.color
        }
        if let a = a as? MarkerAnnotation, let b = b as? MarkerAnnotation {
            return a.path === b.path && a.lineWidth == b.lineWidth
                && a.rotation == b.rotation && a.color == b.color
        }
        if let a = a as? RectAnnotation, let b = b as? RectAnnotation {
            return a.rect == b.rect && a.lineWidth == b.lineWidth
                && a.fillMode == b.fillMode && a.strokeStyle == b.strokeStyle
                && a.roughStyle == b.roughStyle
                && a.rotation == b.rotation && a.color == b.color
        }
        if let a = a as? EllipseAnnotation, let b = b as? EllipseAnnotation {
            return a.rect == b.rect && a.lineWidth == b.lineWidth
                && a.fillMode == b.fillMode && a.strokeStyle == b.strokeStyle
                && a.roughStyle == b.roughStyle
                && a.rotation == b.rotation && a.color == b.color
        }
        if let a = a as? ArrowAnnotation, let b = b as? ArrowAnnotation {
            return a.startPoint == b.startPoint && a.endPoint == b.endPoint
                && a.controlPoint == b.controlPoint && a.style == b.style
                && a.lineWidth == b.lineWidth && a.color == b.color
        }
        if let a = a as? LineAnnotation, let b = b as? LineAnnotation {
            return a.startPoint == b.startPoint && a.endPoint == b.endPoint
                && a.lineWidth == b.lineWidth && a.color == b.color
        }
        if let a = a as? NumberAnnotation, let b = b as? NumberAnnotation {
            return a.center == b.center && a.tip == b.tip
                && a.controlPoint == b.controlPoint && a.number == b.number
                && a.color == b.color && a.size == b.size
        }
        if let a = a as? MosaicAnnotation, let b = b as? MosaicAnnotation {
            return a.rect == b.rect && a.blockSize == b.blockSize
                && a.style == b.style && a.blurRadius == b.blurRadius
        }
        if let a = a as? SpotlightAnnotation, let b = b as? SpotlightAnnotation {
            return a.rect == b.rect
        }
        if let a = a as? MagnifierAnnotation, let b = b as? MagnifierAnnotation {
            return a.center == b.center && a.radius == b.radius
                && a.color == b.color && a.lineWidth == b.lineWidth
                && a.zoom == b.zoom && a.sourceImage === b.sourceImage
                && a.sourceCenter == b.sourceCenter
        }
        if let a = a as? ImageAnnotation, let b = b as? ImageAnnotation {
            return a.image === b.image && a.rect == b.rect && a.rotation == b.rotation
        }
        if let a = a as? EmojiAnnotation, let b = b as? EmojiAnnotation {
            return a.emoji == b.emoji && a.rect == b.rect && a.rotation == b.rotation
        }
        return false
    }

    // MARK: - Mouse Events

// swiftlint:disable:next cyclomatic_complexity
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        defer { updateMarkerPreview(at: point) }
        setHoveredAnnotationIndex(nil)
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isCommandSelecting = modifiers.contains(.command)
        let isExtendingSelection = isCommandSelecting || modifiers.contains(.shift)

        // Action buttons (delete / edit) — clicked, not dragged.
        if !isExtendingSelection,
           let action = hitTestSelectionAction(at: point),
           let idx = selectedIndex {
            activeTextField?.commit()
            switch action {
            case .delete:
                _ = deleteSelectedAnnotation()
            case .edit:
                if let textAnnotation = annotations[idx] as? TextAnnotation {
                    reEditTextAnnotation(at: idx, annotation: textAnnotation)
                }
            case .incrementNumber:
                mutateSelectedAnnotationAtomic { annotation in
                    guard let n = annotation as? NumberAnnotation else { return annotation }
                    return n.withNumber(n.number + 1)
                }
            case .decrementNumber:
                // Sequence badges start at 1 — clamp so "−" can't go lower.
                mutateSelectedAnnotationAtomic { annotation in
                    guard let n = annotation as? NumberAnnotation else { return annotation }
                    return n.withNumber(max(1, n.number - 1))
                }
            case .zoomInMagnifier:
                mutateSelectedAnnotationAtomic { annotation in
                    guard let magnifier = annotation as? MagnifierAnnotation else { return annotation }
                    return magnifier.withZoom(magnifier.zoom + MagnifierAnnotation.zoomStep)
                }
            case .zoomOutMagnifier:
                mutateSelectedAnnotationAtomic { annotation in
                    guard let magnifier = annotation as? MagnifierAnnotation else { return annotation }
                    return magnifier.withZoom(magnifier.zoom - MagnifierAnnotation.zoomStep)
                }
            }
            return
        }

        if activeTool == .eraser {
            activeTextField?.commit()
            selectedIndex = nil
            eraserSelection = EraserSelection(start: point, current: point, didDelete: false)
            captureUndoForPending()
            EditCanvasView.eraserCursor.set()
            needsDisplay = true
            return
        }

        // Selection handles (rotate / curve / tip) take priority over body
        // drags so the user can grab a handle that visually overlaps the
        // annotation it controls.
        if !isCommandSelecting,
           let kind = hitTestSelectionHandle(at: point),
           let idx = selectedIndex {
            activeTextField?.commit()
            let original = annotations[idx]
            let center = NSPoint(x: original.boundingRect.midX, y: original.boundingRect.midY)
            let startAngle = atan2(point.y - center.y, point.x - center.x)
            handleDragState = HandleDragState(
                kind: kind,
                index: idx,
                original: original,
                startMouse: point,
                startAngle: startAngle,
                startRotation: original.rotation
            )
            captureUndoForPending()
            NSCursor.closedHand.set()
            return
        }

        // Universal: clicking on any draggable existing annotation starts a
        // drag, regardless of which tool is selected (or none). Drawing tools
        // only take over for clicks on empty canvas.
        if let idx = hitTestAnnotation(at: point) {
            // Commit any in-progress text edit before grabbing something else.
            activeTextField?.commit()
            if isExtendingSelection {
                toggleSelection(of: idx)
                refreshCursorAtCurrentLocation()
                return
            }
            if event.clickCount >= 2,
               selectedIndexes.count == 1,
               selectedIndex == idx,
               let textAnnotation = annotations[idx] as? TextAnnotation {
                reEditTextAnnotation(at: idx, annotation: textAnnotation)
                return
            }
            if selectedIndexes.contains(idx), selectedIndexes.count > 1 {
                setSelectedIndexes(selectedIndexes, primary: idx)
            } else {
                selectedIndex = idx
            }
            let originals = Dictionary(
                uniqueKeysWithValues: validSelectedIndexes.map { ($0, annotations[$0]) }
            )
            dragState = DragState(
                index: idx,
                startMouse: point,
                originals: originals,
                didDrag: false
            )
            captureUndoForPending()
            NSCursor.closedHand.set()
            return
        }

        // Click on empty canvas: commit any in-progress text edit and
        // clear the current selection so adjust-mode chrome dismisses;
        // the active tool then takes over (if any).
        let wasEditingText = activeTextField != nil
        activeTextField?.commit()
        if activeTool == .none {
            let initialIndexes: Set<Int> = isExtendingSelection ? selectedIndexes : []
            marqueeSelection = MarqueeSelection(
                start: point, current: point, initialIndexes: initialIndexes
            )
            setSelectedIndexes(initialIndexes)
            window?.makeFirstResponder(self)
            return
        }
        // Command-clicking empty space preserves the selection without
        // drawing. Shift remains available for constrained shape creation.
        guard !isCommandSelecting else { return }
        selectedIndex = nil

        guard activeTool != .none else { return }

        switch activeTool {
        case .none, .scrollCapture, .eraser:
            return

        case .emoji:
            if stampCurrentEmoji(at: point) {
                onEmojiStamped?()
            }

        case .pen:
            currentPenPoints = [point]

        case .marker:
            currentMarkerPoints = [point]
            updateMarkerPreview(at: point)

        case .rectangle, .ellipse:
            shapeStart = point
            shapeCurrent = point
            shapeRoughSeed = RoughShapeStyle.randomSeed()

        case .arrow, .line, .spotlight, .mosaic:
            shapeStart = point
            shapeCurrent = point
            shapeRoughSeed = nil

        case .magnifier:
            shapeStart = point
            shapeCurrent = point
            shapeRoughSeed = nil
            // Resolve the base image once; both the live preview and the
            // committed lens sample it.
            magnifierBaseImage = resolveBaseImageForEditing()

        case .numbered:
            pendingNumberCreate = PendingNumberCreate(start: point, current: point)

        case .text:
            pendingTextCreate = PendingTextCreate(start: point, current: point, wasEditing: wasEditingText)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        setHoveredAnnotationIndex(nil)
        // Keep the footprint under the brush tip while painting.
        updateMarkerPreview(at: point)

        if let state = handleDragState {
            // First mutation of the handle drag — commit the pre-drag snapshot
            // so undo can roll back to before the rotate/curve/tip.
            commitPendingUndo()
            applyHandleDrag(state: state, currentMouse: point)
            return
        }

        if var state = dragState {
            if !state.didDrag {
                let distance = hypot(point.x - state.startMouse.x, point.y - state.startMouse.y)
                guard distance >= dragThreshold else { return }
                state.didDrag = true
                dragState = state
                commitPendingUndo()
            }
            let delta = NSPoint(
                x: point.x - state.startMouse.x,
                y: point.y - state.startMouse.y
            )
            var didMove = false
            for (idx, original) in state.originals where idx < annotations.count {
                annotations[idx] = annotationForBodyDrag(original, by: delta)
                didMove = true
            }
            if didMove {
                needsDisplay = true
            }
            return
        }

        if eraserSelection != nil {
            updateEraserSelection(to: point)
            return
        }

        if marqueeSelection != nil {
            updateMarqueeSelection(to: point)
            return
        }

        // Number tool: drag pulls an arrow tip out of the badge — preview
        // it live and commit on mouseUp.
        if var pending = pendingNumberCreate {
            pending.current = point
            pendingNumberCreate = pending
            needsDisplay = true
            return
        }
        if var pending = pendingTextCreate {
            if currentTextCallout {
                pending.current = point
                pendingTextCreate = pending
                needsDisplay = true
            } else if hypot(point.x - pending.start.x, point.y - pending.start.y) >= dragThreshold {
                pendingTextCreate = nil
            }
            return
        }

        guard activeTool != .none else { return }

        switch activeTool {
        case .none, .scrollCapture, .numbered, .text, .eraser, .emoji:
            return

        case .pen:
            appendStrokePoint(point, to: &currentPenPoints)
            needsDisplay = true

        case .marker:
            appendStrokePoint(point, to: &currentMarkerPoints)
            needsDisplay = true

        case .rectangle, .ellipse, .arrow, .line, .spotlight, .mosaic, .magnifier:
            shapeCurrent = point
            needsDisplay = true
        }
    }

// swiftlint:disable:next cyclomatic_complexity function_body_length
    override func mouseUp(with event: NSEvent) {
        if marqueeSelection != nil {
            updateMarqueeSelection(to: convert(event.locationInWindow, from: nil))
            marqueeSelection = nil
            notifySelectionChanged()
            needsDisplay = true
            refreshCursorAtCurrentLocation()
            return
        }

        // 0. Handle drag (rotate / curve) — commit current state and exit.
        if handleDragState != nil {
            handleDragState = nil
            // If the user only clicked a handle without dragging, the
            // pending snapshot was never committed by mouseDragged — drop it
            // so the undo stack doesn't grow no-op entries.
            discardPendingUndo()
            needsDisplay = true
            refreshCursorAtCurrentLocation()
            return
        }

        // 1. Drag interaction on existing annotation. In any tool, a click
        // (with or without drag) keeps the annotation selected so the
        // adjust-mode chrome appears. Drag also moves it.
        if let state = dragState {
            dragState = nil
            // Click without drag → no mutation happened; drop the stash.
            discardPendingUndo()
            if state.didDrag {
                setSelectedIndexes(Set(state.originals.keys), primary: state.index)
            } else {
                selectedIndex = state.index
            }
            refreshCursorAtCurrentLocation()
            return
        }

        if let selection = eraserSelection {
            eraserSelection = nil
            if !selection.didDelete {
                discardPendingUndo()
            }
            needsDisplay = true
            refreshCursorAtCurrentLocation()
            return
        }

        // 2. Pending number create — commits whether or not the user dragged.
        // No drag (or short drag) → no arrow. Drag past the minimum arrow
        // distance → tip is the drag end and an arrow points at it.
        if let pending = pendingNumberCreate {
            pendingNumberCreate = nil
            let dragDist = hypot(
                pending.current.x - pending.start.x,
                pending.current.y - pending.start.y
            )
            let tip: NSPoint? = dragDist >= NumberAnnotation.arrowMinDistance(for: currentNumberSize)
                ? pending.current
                : nil
            recordUndo()
            annotations.append(NumberAnnotation(
                center: pending.start,
                tip: tip,
                number: numberCounter,
                color: currentColor,
                size: currentNumberSize
            ))
            numberCounter += 1
            needsDisplay = true
            refreshCursorAtCurrentLocation()
            return
        }

        // 3. Pending text create (skip if same click just committed an edit)
        if let pending = pendingTextCreate {
            pendingTextCreate = nil
            if !pending.wasEditing {
                let calloutTip: NSPoint? = {
                    guard currentTextCallout else { return nil }
                    let dragDist = hypot(
                        pending.current.x - pending.start.x,
                        pending.current.y - pending.start.y
                    )
                    return dragDist >= TextAnnotation.calloutArrowMinDistance
                        ? pending.current
                        : nil
                }()
                beginTextEditing(
                    bottomLeft: newTextOrigin(
                        forClickAt: pending.start,
                        fontSize: currentFontSize,
                        fontName: currentFontName
                    ),
                    fontSize: currentFontSize,
                    fontName: currentFontName,
                    color: currentColor,
                    hasStroke: currentTextStroke,
                    hasCallout: currentTextCallout,
                    calloutTip: calloutTip
                )
            }
            return
        }

        guard activeTool != .none else { return }

        switch activeTool {
        case .none, .scrollCapture, .numbered, .text, .eraser, .emoji:
            return

        case .pen:
            if let points = currentPenPoints, !points.isEmpty {
                recordUndo()
                annotations.append(PenAnnotation(
                    path: NSBezierPath.smoothed(through: points),
                    color: currentColor,
                    lineWidth: currentLineWidth
                ))
                currentPenPoints = nil
            }

        case .marker:
            if let points = currentMarkerPoints, !points.isEmpty {
                recordUndo()
                annotations.append(MarkerAnnotation(
                    path: NSBezierPath.smoothed(through: points),
                    color: currentMarkerColor,
                    lineWidth: currentMarkerLineWidth
                ))
                currentMarkerPoints = nil
            }

        case .spotlight:
            if let start = shapeStart, let end = shapeCurrent {
                let rect = rectFromTwoPoints(start, end)
                if rect.width > 2, rect.height > 2 {
                    recordUndo()
                    annotations.append(SpotlightAnnotation(rect: rect))
                }
            }
            shapeStart = nil
            shapeCurrent = nil

        case .mosaic:
            if let start = shapeStart, let end = shapeCurrent {
                let rect = rectFromTwoPoints(start, end)
                if rect.width > 2, rect.height > 2,
                   let baseImage = resolveBaseImageForEditing(),
                   let region = MosaicTool.createMosaicRegion(
                       rect: rect,
                       imageSize: bounds.size,
                       baseImage: baseImage,
                       blockSize: currentMosaicBlockSize,
                       style: currentMosaicStyle,
                       blurRadius: currentMosaicBlurRadius
                   ) {
                    recordUndo()
                    annotations.append(MosaicAnnotation(
                        rect: region.rect,
                        pixelatedImage: region.pixelatedImage,
                        blockSize: currentMosaicBlockSize,
                        style: currentMosaicStyle,
                        blurRadius: currentMosaicBlurRadius
                    ))
                }
            }
            shapeStart = nil
            shapeCurrent = nil

        case .magnifier:
            if let start = shapeStart, let end = shapeCurrent,
               let baseImage = magnifierBaseImage {
                // The press point is the lens center; the drag distance is
                // its radius, so the lens grows outward from where the user
                // pressed.
                let radius = hypot(end.x - start.x, end.y - start.y)
                if radius >= MagnifierAnnotation.minRadius {
                    recordUndo()
                    annotations.append(MagnifierAnnotation(
                        center: start,
                        radius: radius,
                        color: currentColor,
                        lineWidth: currentLineWidth,
                        zoom: MagnifierAnnotation.defaultZoom,
                        sourceImage: baseImage
                    ))
                }
            }
            shapeStart = nil
            shapeCurrent = nil
            magnifierBaseImage = nil

        case .rectangle:
            if let start = shapeStart, let current = shapeCurrent {
                let end = constrainedShapeEnd(from: start, to: current, tool: .rectangle, modifiers: event.modifierFlags)
                let rect = rectFromTwoPoints(start, end)
                if rect.width > 2, rect.height > 2 {
                    recordUndo()
                    annotations.append(RectAnnotation(
                        rect: rect,
                        color: currentColor,
                        lineWidth: currentLineWidth,
                        fillMode: currentShapeFillMode,
                        strokeStyle: currentShapeStrokeStyle,
                        roughStyle: RoughShapeStyle.make(
                            seed: shapeRoughSeed ?? RoughShapeStyle.randomSeed(),
                            rect: rect,
                            lineWidth: currentLineWidth
                        )
                    ))
                }
            }
            shapeStart = nil
            shapeCurrent = nil

        case .ellipse:
            if let start = shapeStart, let current = shapeCurrent {
                let end = constrainedShapeEnd(from: start, to: current, tool: .ellipse, modifiers: event.modifierFlags)
                let rect = rectFromTwoPoints(start, end)
                if rect.width > 2, rect.height > 2 {
                    recordUndo()
                    annotations.append(EllipseAnnotation(
                        rect: rect,
                        color: currentColor,
                        lineWidth: currentLineWidth,
                        fillMode: currentShapeFillMode,
                        strokeStyle: currentShapeStrokeStyle,
                        roughStyle: RoughShapeStyle.make(
                            seed: shapeRoughSeed ?? RoughShapeStyle.randomSeed(),
                            rect: rect,
                            lineWidth: currentLineWidth
                        )
                    ))
                }
            }
            shapeStart = nil
            shapeCurrent = nil

        case .arrow:
            if let start = shapeStart, let current = shapeCurrent {
                let end = constrainedShapeEnd(from: start, to: current, tool: .arrow, modifiers: event.modifierFlags)
                let dist = hypot(end.x - start.x, end.y - start.y)
                if dist > 5 {
                    recordUndo()
                    annotations.append(ArrowAnnotation(
                        startPoint: start,
                        endPoint: end,
                        color: currentColor,
                        lineWidth: currentLineWidth,
                        style: currentArrowStyle
                    ))
                }
            }
            shapeStart = nil
            shapeCurrent = nil

        case .line:
            if let start = shapeStart, let current = shapeCurrent {
                let end = constrainedShapeEnd(from: start, to: current, tool: .line, modifiers: event.modifierFlags)
                let dist = hypot(end.x - start.x, end.y - start.y)
                if dist > 5 {
                    recordUndo()
                    annotations.append(LineAnnotation(
                        startPoint: start,
                        endPoint: end,
                        color: currentColor,
                        lineWidth: currentLineWidth
                    ))
                }
            }
            shapeStart = nil
            shapeCurrent = nil
        }

        shapeRoughSeed = nil
        needsDisplay = true
        refreshCursorAtCurrentLocation()
    }

    override func flagsChanged(with event: NSEvent) {
        if shapeStart != nil, constrainsShapeWithShift(activeTool) {
            needsDisplay = true
        }
        super.flagsChanged(with: event)
    }
}

#endif
