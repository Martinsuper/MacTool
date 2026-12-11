#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 EditCanvasView 主体拆出的扩展（结构性拆分）。
import AppKit

extension EditCanvasView {
    // MARK: - Drawing

// swiftlint:disable:next cyclomatic_complexity function_body_length
    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        let didClip: Bool
        if let radius = beautifyCornerRadius {
            context.saveGState()
            beautifyCornerMask.clip(context, to: bounds, radius: radius)
            didClip = true
        } else {
            didClip = false
        }

        if let image = previewImage ?? externalBaseImage ?? overrideBaseImage ?? windowBaseImage {
            if drawsTransparencyBackdrop, Self.hasAlphaChannel(image) {
                BeautifyRenderer.drawCheckerboard(in: bounds)
            }
            image.draw(in: NSRect(origin: .zero, size: bounds.size))
        }

        let liveSpotlightRect: NSRect? = {
            guard
                activeTool == .spotlight,
                let start = shapeStart,
                let current = shapeCurrent
            else { return nil }
            let rect = rectFromTwoPoints(start, current)
            return rect.width > 0 && rect.height > 0 ? rect : nil
        }()
        drawCommittedAnnotations(
            in: context,
            bounds: bounds,
            additionalSpotlightRect: liveSpotlightRect,
            forDisplay: true
        )

        drawActiveTextCalloutBackground(in: context)

        let selected = validSelectedIndexes
        if let idx = hoveredAnnotationIndex,
           annotations.indices.contains(idx),
           !selected.contains(idx) {
            drawHoverHighlight(for: annotations[idx], in: context)
        }

        // Selection chrome — drawn on top so it's always reachable.
        if marqueeSelection == nil, selected.count == 1, let idx = selected.first {
            drawSelectionHandles(for: annotations[idx], in: context)
        } else {
            for idx in selected {
                drawSelectionOutline(for: annotations[idx], in: context)
            }
        }

        // Draw in-progress pen stroke (smoothed live so the preview matches
        // what gets committed on mouseUp).
        if let points = currentPenPoints, !points.isEmpty {
            let path = NSBezierPath.smoothed(through: points)
            currentColor.setStroke()
            path.lineWidth = currentLineWidth
            path.stroke()
        }

        // Draw in-progress marker stroke (semi-transparent, brush × 6).
        if let points = currentMarkerPoints, !points.isEmpty {
            let path = NSBezierPath.smoothed(through: points)
            NSGraphicsContext.saveGraphicsState()
            let stroke = currentMarkerColor.withAlphaComponent(1.0)
            stroke.setStroke()
            path.lineWidth = currentMarkerLineWidth * MarkerAnnotation.brushScale
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            context.setAlpha(MarkerAnnotation.markerAlpha)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            path.stroke()
            context.endTransparencyLayer()
            context.setAlpha(1.0)
            NSGraphicsContext.restoreGraphicsState()
        }

        // Draw in-progress shape preview
        if let start = shapeStart, let rawCurrent = shapeCurrent {
            let current = constrainedShapeEnd(
                from: start,
                to: rawCurrent,
                tool: activeTool,
                modifiers: NSEvent.modifierFlags
            )
            context.setStrokeColor(currentColor.cgColor)
            context.setLineWidth(currentLineWidth)

            switch activeTool {
            case .rectangle:
                let rect = rectFromTwoPoints(start, current)
                RectAnnotation(
                    rect: rect,
                    color: currentColor,
                    lineWidth: currentLineWidth,
                    fillMode: currentShapeFillMode,
                    strokeStyle: currentShapeStrokeStyle,
                    roughStyle: previewRoughStyle(for: rect)
                ).draw(in: context, bounds: bounds)
            case .ellipse:
                let rect = rectFromTwoPoints(start, current)
                EllipseAnnotation(
                    rect: rect,
                    color: currentColor,
                    lineWidth: currentLineWidth,
                    fillMode: currentShapeFillMode,
                    strokeStyle: currentShapeStrokeStyle,
                    roughStyle: previewRoughStyle(for: rect)
                ).draw(in: context, bounds: bounds)
            case .mosaic:
                // Mosaic preview: a semi-transparent gray fill marking the
                // region that will be pixelated on mouseUp.
                let rect = rectFromTwoPoints(start, current)
                context.setFillColor(NSColor.gray.withAlphaComponent(0.5).cgColor)
                context.fill(rect)
            case .spotlight:
                // The preview is composited with committed spotlights above,
                // so multiple highlight windows share one dimming layer.
                break
            case .line:
                context.setLineCap(.round)
                context.move(to: start)
                context.addLine(to: current)
                context.strokePath()
            case .arrow:
                // Defer to ArrowAnnotation so the live drag preview is
                // pixel-identical to the committed shape — anything else
                // creates a visible snap on mouseUp.
                ArrowAnnotation(
                    startPoint: start,
                    endPoint: current,
                    color: currentColor,
                    lineWidth: currentLineWidth,
                    style: currentArrowStyle
                ).draw(in: context, bounds: bounds)
            case .magnifier:
                // Live lens preview — centered on the press point, radius
                // following the drag, sampling the base image cached when
                // the drag began.
                let radius = hypot(current.x - start.x, current.y - start.y)
                if radius > 6, let baseImage = magnifierBaseImage {
                    MagnifierAnnotation(
                        center: start,
                        radius: radius,
                        color: currentColor,
                        lineWidth: currentLineWidth,
                        zoom: MagnifierAnnotation.defaultZoom,
                        sourceImage: baseImage
                    ).draw(in: context, bounds: bounds)
                }
            default:
                break
            }
        }

        if let eraserSelection {
            drawEraserSelection(
                rectFromTwoPoints(eraserSelection.start, eraserSelection.current),
                in: context
            )
        }

        if let marqueeSelection, marqueeSelection.didDrag {
            drawMarqueeSelection(
                rectFromTwoPoints(marqueeSelection.start, marqueeSelection.current),
                in: context
            )
        }

        // Draw number-tool preview while dragging — committed lazily on
        // mouseUp, but the user expects to see the badge + arrow track the
        // cursor live like the arrow tool does.
        if let pending = pendingNumberCreate {
            let tip: NSPoint? = (pending.current == pending.start) ? nil : pending.current
            let preview = NumberAnnotation(
                center: pending.start,
                tip: tip,
                number: numberCounter,
                color: currentColor,
                size: currentNumberSize
            )
            preview.draw(in: context, bounds: bounds)
        }

        if let pending = pendingTextCreate, currentTextCallout {
            TextAnnotation(
                text: "",
                origin: newTextOrigin(
                    forClickAt: pending.start,
                    fontSize: currentFontSize,
                    fontName: currentFontName
                ),
                color: currentColor,
                fontSize: currentFontSize,
                fontName: currentFontName,
                hasStroke: currentTextStroke,
                hasCallout: true,
                calloutTip: pending.current == pending.start ? nil : pending.current
            ).draw(in: context, bounds: bounds)
        }

        if activeTool == .emoji, let currentEmoji, let emojiPreviewPoint {
            context.saveGState()
            context.setAlpha(0.45)
            EmojiAnnotation(
                emoji: currentEmoji,
                rect: emojiRect(centeredAt: emojiPreviewPoint)
            ).draw(in: context, bounds: bounds)
            context.restoreGState()
        }

        drawMarkerPreview()

        if didClip {
            context.restoreGState()
        }
    }

    static func hasAlphaChannel(_ image: NSImage) -> Bool {
        guard let cgImage = image.cgImagePreservingBacking() else { return false }
        switch cgImage.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            return true
        }
    }

    func drawActiveTextCalloutBackground(in context: CGContext) {
        guard let field = activeTextField, field.hasCallout else { return }
        let fontSize = field.font?.pointSize ?? currentFontSize
        TextAnnotation(
            text: field.stringValue,
            origin: field.annotationOrigin,
            color: field.annotationColor,
            fontSize: fontSize,
            fontName: field.annotationFontName,
            rotation: field.rotation,
            hasStroke: field.hasStroke,
            hasCallout: field.hasCallout,
            calloutTip: field.calloutTip,
            secondCalloutTip: field.secondCalloutTip
        ).drawCalloutBackgroundOnly(in: context, bodyRect: field.frame)
    }

    func drawMarqueeSelection(_ rect: NSRect, in context: CGContext) {
        context.saveGState()
        context.setFillColor(NSColor.selectedControlColor.withAlphaComponent(0.15).cgColor)
        context.fill(rect)
        context.setStrokeColor(NSColor.selectedControlColor.cgColor)
        context.setLineWidth(1)
        context.stroke(rect)
        context.restoreGState()
    }

    func drawEraserSelection(_ rect: NSRect, in context: CGContext) {
        guard rect.width > 0 || rect.height > 0 else { return }
        context.saveGState()
        context.setFillColor(NSColor.systemRed.withAlphaComponent(0.13).cgColor)
        context.fill(rect)
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.85).cgColor)
        context.setLineWidth(3)
        context.setLineDash(phase: 0, lengths: [6, 4])
        context.stroke(rect.insetBy(dx: 1.5, dy: 1.5))
        context.setStrokeColor(NSColor.systemRed.withAlphaComponent(0.9).cgColor)
        context.setLineWidth(1.5)
        context.setLineDash(phase: 0, lengths: [6, 4])
        context.stroke(rect.insetBy(dx: 0.75, dy: 0.75))
        context.restoreGState()
    }

    override func scrollWheel(with event: NSEvent) {
        guard hasPreviewImage || overrideBaseImage != nil else {
            super.scrollWheel(with: event)
            return
        }

        enclosingScrollView?.scrollWheel(with: event)
    }

    func drawCommittedAnnotations(
        in context: CGContext,
        bounds: NSRect,
        additionalSpotlightRect: NSRect? = nil,
        forDisplay: Bool = false
    ) {
        var spotlightRects: [NSRect] = []
        for annotation in annotations {
            if let spotlight = annotation as? SpotlightAnnotation {
                spotlightRects.append(spotlight.rect)
            } else if forDisplay, var image = annotation as? ImageAnnotation, let preview = image.displayPreview {
                // Only screen rendering uses the preview. Composite/export
                // calls retain the full-resolution source-profile pixels.
                let deviceRect = context.convertToDeviceSpace(image.rect)
                if deviceRect.width <= CGFloat(preview.image.width), deviceRect.height <= CGFloat(preview.image.height) {
                    image.readyImage = preview.image
                }
                image.drawApplyingTransforms(in: context, bounds: bounds)
            } else {
                annotation.drawApplyingTransforms(in: context, bounds: bounds)
            }
        }
        if let additionalSpotlightRect {
            spotlightRects.append(additionalSpotlightRect)
        }
        SpotlightAnnotation.drawDimmingOverlay(
            highlightRects: spotlightRects,
            in: context,
            bounds: bounds
        )
    }

    // MARK: - Composite

    func compositeImage(
        fallbackBaseImage: NSImage?,
        beautifyPreset: BeautifyPreset? = nil,
        beautifyShadowSize: CGFloat = BeautifyRenderer.shadowSizeDefault,
        wallpaperImage: NSImage? = nil,
        annotationClipMask: NSImage? = nil,
        beautifyInnerClipRadius: CGFloat? = BeautifyRenderer.innerCornerRadius
    ) -> NSImage? {
        guard let baseImage = previewImage ?? fallbackBaseImage else { return nil }

        let innerImage: NSImage
        if annotations.isEmpty {
            innerImage = baseImage
        } else if
            let compositeRep = Self.makeCompositeBitmapRep(matching: baseImage),
            let graphicsContext = NSGraphicsContext(bitmapImageRep: compositeRep) {
            let imageBounds = NSRect(origin: .zero, size: baseImage.size)
            let annotationBounds = NSRect(origin: .zero, size: bounds.size)

            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphicsContext
            graphicsContext.imageInterpolation = .high
            baseImage.draw(
                in: imageBounds,
                from: NSRect(origin: .zero, size: baseImage.size),
                operation: .copy,
                fraction: 1.0
            )

            let context = graphicsContext.cgContext
            if let annotationClipMask {
                _ = WindowEffects.clip(context, toAlphaOf: annotationClipMask, in: imageBounds)
            }
            context.saveGState()
            if annotationBounds.width > 0, annotationBounds.height > 0 {
                let scaleX = imageBounds.width / annotationBounds.width
                let scaleY = imageBounds.height / annotationBounds.height
                context.scaleBy(x: scaleX, y: scaleY)
            }
            drawCommittedAnnotations(in: context, bounds: annotationBounds)
            context.restoreGState()
            graphicsContext.flushGraphics()

            NSGraphicsContext.restoreGraphicsState()

            let merged = NSImage(size: baseImage.size)
            merged.addRepresentation(compositeRep)
            innerImage = merged
        } else {
            innerImage = baseImage
        }

        guard let orientedImage = imageRotation.render(innerImage) else { return nil }
        if let preset = beautifyPreset {
            let rendered = BeautifyRenderer.render(
                innerImage: orientedImage,
                preset: preset,
                wallpaperImage: wallpaperImage,
                shadowSize: beautifyShadowSize,
                innerClipRadius: beautifyInnerClipRadius
            )
            return rendered
        }
        return orientedImage
    }

    static func makeCompositeBitmapRep(matching image: NSImage) -> NSBitmapImageRep? {
        guard let cgImage = image.cgImagePreservingBacking() else { return nil }
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: cgImage.width,
            pixelsHigh: cgImage.height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        rep?.size = image.size
        return rep
    }

    func loadPreviewImage(_ image: NSImage) {
        cancelInFlightInteraction()
        previewImage = image
        geometryVersion = UUID()
        setFrameSize(image.size)
        needsDisplay = true
    }

    func updateViewportSize(_ size: NSSize) {
        guard !hasPreviewImage else { return }
        frameRotation = 0
        setFrameSize(NSSize(width: size.width * presentationScale, height: size.height * presentationScale))
        setBoundsSize(size)
        frameRotation = imageRotation.degrees
        needsDisplay = true
    }

    /// Keep annotations anchored to the same screen content when the capture
    /// viewport moves or its minimum edges are resized. Annotation geometry is
    /// stored in canvas-local coordinates, so a viewport-origin change needs
    /// the inverse translation. Apply the same translation to history snapshots
    /// so undo/redo cannot restore geometry from the previous viewport origin.
    func preserveAnnotationScreenPositions(
        from oldViewport: NSRect,
        to newViewport: NSRect
    ) {
        let displayDelta = NSPoint(
            x: oldViewport.minX - newViewport.minX,
            y: oldViewport.minY - newViewport.minY
        )
        let localDelta = imageRotation.documentDelta(fromDisplay: displayDelta)
        let delta = NSPoint(x: localDelta.x / presentationScale, y: localDelta.y / presentationScale)
        translateAnnotationCoordinates(by: delta)
    }

    func preserveAnnotationImagePositions(from oldCrop: NSRect, to newCrop: NSRect) {
        guard oldCrop.width > 0, oldCrop.height > 0 else { return }
        translateAnnotationCoordinates(by: NSPoint(
            x: (oldCrop.minX - newCrop.minX) * bounds.width / oldCrop.width,
            y: (oldCrop.minY - newCrop.minY) * bounds.height / oldCrop.height
        ))
    }

    func translateAnnotationCoordinates(by delta: NSPoint) {
        guard delta != .zero else { return }

        activeTextField?.commit()

        func translatedAnnotations(_ source: [Annotation]) -> [Annotation] {
            source.map { $0.translated(by: delta) }
        }

        func translatedSnapshot(_ snapshot: EditorSnapshot) -> EditorSnapshot {
            EditorSnapshot(
                annotations: translatedAnnotations(snapshot.annotations),
                numberCounter: snapshot.numberCounter,
                imageRotation: snapshot.imageRotation
            )
        }

        func translatedState(_ state: RestorableState) -> RestorableState {
            RestorableState(
                annotations: translatedAnnotations(state.annotations),
                numberCounter: state.numberCounter,
                selectedIndexes: state.selectedIndexes,
                primarySelectedIndex: state.primarySelectedIndex,
                undoStack: state.undoStack.map(translatedSnapshot),
                redoStack: state.redoStack.map(translatedSnapshot),
                previewImage: state.previewImage,
                imageRotation: state.imageRotation,
                canvasSize: state.canvasSize,
                presentationScale: state.presentationScale
            )
        }

        annotations = translatedAnnotations(annotations)
        undoStack = undoStack.map(translatedSnapshot)
        redoStack = redoStack.map(translatedSnapshot)
        pendingSnapshot = pendingSnapshot.map(translatedSnapshot)
        confirmDoubleClickBaseline = confirmDoubleClickBaseline.map(translatedState)
        needsDisplay = true
        refreshCursorAtCurrentLocation()
    }

    // MARK: - Helpers

    func resolveBaseImageForEditing() -> NSImage? {
        if let previewImage {
            return previewImage
        }

        if let overrideBaseImage {
            return overrideBaseImage
        }

        if let windowBaseImage {
            return windowBaseImage
        }

        if let snapshot = preSnapshot, let rect = captureRect, let screen = captureScreen {
            if let cropped = ScreenCapturer.crop(from: snapshot, captureRect: rect, screen: screen) {
                return cropped
            }
        }

        guard let rect = captureRect, let screen = captureScreen else { return nil }
        return ScreenCapturer.capture(rect: rect, screen: screen)
    }

    func cancelInFlightInteraction() {
        currentPenPoints = nil
        currentMarkerPoints = nil
        shapeStart = nil
        shapeCurrent = nil
        shapeRoughSeed = nil
        magnifierBaseImage = nil
        dragState = nil
        handleDragState = nil
        pendingNumberCreate = nil
        pendingTextCreate = nil
        emojiPreviewPoint = nil
        markerPreviewPoint = nil
        hoveredAnnotationIndex = nil
        if eraserSelection?.didDelete != true {
            discardPendingUndo()
        }
        eraserSelection = nil
        marqueeSelection = nil
        selectedIndex = nil
        activeTextField?.cancel()
    }

    /// Append a point to a stroke buffer, dropping samples that are too
    /// close to the previous one. Sub-pixel-spaced samples just bloat the
    /// path and amplify noise without adding visible detail.
    func appendStrokePoint(_ point: NSPoint, to buffer: inout [NSPoint]?) {
        guard buffer != nil else { return }
        if let last = buffer?.last, hypot(point.x - last.x, point.y - last.y) < 1.0 {
            return
        }
        buffer?.append(point)
    }

    /// Topmost annotation under `point` that the user can grab.
    func hitTestAnnotation(at point: NSPoint) -> Int? {
        for i in annotations.indices.reversed() where annotations[i].containsPoint(point) {
            return i
        }
        return nil
    }

    var canShowHoverHighlight: Bool {
        activeTextField == nil
            && activeTool != .eraser
            && dragState == nil
            && handleDragState == nil
            && eraserSelection == nil
            && marqueeSelection == nil
            && currentPenPoints == nil
            && currentMarkerPoints == nil
            && shapeStart == nil
            && pendingNumberCreate == nil
            && pendingTextCreate == nil
    }

    func setHoveredAnnotationIndex(_ index: Int?) {
        let resolved = index.flatMap { annotations.indices.contains($0) ? $0 : nil }
        guard hoveredAnnotationIndex != resolved else { return }
        hoveredAnnotationIndex = resolved
        needsDisplay = true
    }

    func updateHoverHighlight(at point: NSPoint) {
        guard canShowHoverHighlight, bounds.contains(point) else {
            setHoveredAnnotationIndex(nil)
            return
        }
        setHoveredAnnotationIndex(hitTestAnnotation(at: point))
    }

    func updateMarqueeSelection(to point: NSPoint) {
        guard var selection = marqueeSelection else { return }
        selection.current = point
        if !selection.didDrag {
            guard hypot(point.x - selection.start.x, point.y - selection.start.y) >= dragThreshold else {
                return
            }
            selection.didDrag = true
            discardPotentialConfirmDoubleClick()
        }
        marqueeSelection = selection
        let rect = rectFromTwoPoints(selection.start, point)
        let intersecting = Set(annotations.indices.filter {
            annotationSelectionBounds(annotations[$0]).intersects(rect)
        })
        setSelectedIndexes(selection.initialIndexes.union(intersecting))
        needsDisplay = true
    }

    func updateEraserSelection(to point: NSPoint) {
        guard var selection = eraserSelection else { return }
        selection.current = point
        eraseAnnotations(in: rectFromTwoPoints(selection.start, point), selection: &selection)
        eraserSelection = selection
        needsDisplay = true
    }

    func eraseAnnotations(in rect: NSRect, selection: inout EraserSelection) {
        guard rect.width >= 1 || rect.height >= 1 else { return }
        let kept = annotations.filter { !annotationSelectionBounds($0).intersects(rect) }
        guard kept.count != annotations.count else { return }

        if !selection.didDelete {
            commitPendingUndo()
            selection.didDelete = true
        }
        annotations = kept
        selectedIndex = nil
        resetNumberCounterIfNumberAnnotationsAreGone()
        refreshCursorAtCurrentLocation()
    }

    func annotationSelectionBounds(_ annotation: Annotation) -> NSRect {
        var rect = annotation.boundingRect
        if let line = annotation as? LineAnnotation {
            // Horizontal/vertical segments have an empty geometric box, but
            // their visible stroke must still participate in rectangle hits.
            rect = rect.insetBy(dx: -line.lineWidth / 2, dy: -line.lineWidth / 2)
        }
        guard annotation.supportsRotation, annotation.rotation != 0 else { return rect }

        let corners = [
            NSPoint(x: rect.minX, y: rect.minY),
            NSPoint(x: rect.minX, y: rect.maxY),
            NSPoint(x: rect.maxX, y: rect.minY),
            NSPoint(x: rect.maxX, y: rect.maxY)
        ].map { rotated($0, for: annotation) }

        guard let first = corners.first else { return rect }
        var minX = first.x
        var maxX = first.x
        var minY = first.y
        var maxY = first.y
        for point in corners.dropFirst() {
            minX = min(minX, point.x)
            maxX = max(maxX, point.x)
            minY = min(minY, point.y)
            maxY = max(maxY, point.y)
        }
        return NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Force-commit any in-progress text. Called by the controller when
    /// switching tools or activating actions like save/confirm so the
    /// floating editor's contents make it into the composite.
    func commitActiveTextEditing() {
        activeTextField?.commit()
    }

    var isTextEditing: Bool {
        activeTextField != nil
    }

    func newTextOrigin(forClickAt point: NSPoint, fontSize: CGFloat, fontName: String?) -> NSPoint {
        let font = TextAnnotation.font(named: fontName, size: fontSize)
        return NSPoint(
            x: point.x,
            y: point.y - TextAnnotation.lineHeight(for: font)
        )
    }

    func beginTextEditing(
        bottomLeft: NSPoint,
        fontSize: CGFloat,
        fontName: String?,
        color: NSColor,
        hasStroke: Bool,
        hasCallout: Bool,
        calloutTip: NSPoint? = nil,
        secondCalloutTip: NSPoint? = nil,
        initialText: String = "",
        rotation: CGFloat = 0,
        replacingIndex: Int? = nil
    ) {
        let font = TextAnnotation.font(named: fontName, size: fontSize)
        let lineHeight = TextAnnotation.lineHeight(for: font)

        // Capture the pre-edit state BEFORE we remove a re-edited annotation
        // from the array, so undo can restore the original cleanly.
        captureUndoForPending()

        // Hide the source annotation while editing so it isn't drawn under
        // the field. Stash it for cancel-restore.
        if let idx = replacingIndex,
           idx < annotations.count,
           let original = annotations[idx] as? TextAnnotation {
            annotations.remove(at: idx)
            editingOriginalAnnotation = original
            editingOriginalIndex = idx
            needsDisplay = true
        } else {
            editingOriginalAnnotation = nil
            editingOriginalIndex = nil
        }

        let initialSize = TextAnnotation.editorSize(for: initialText, font: font)
        let contentHeight = max(initialSize.height, lineHeight)
        let fieldRect: NSRect
        if hasCallout {
            fieldRect = NSRect(
                x: bottomLeft.x - TextAnnotation.calloutHorizontalPadding,
                y: bottomLeft.y - TextAnnotation.calloutVerticalPadding,
                width: initialSize.width + TextAnnotation.calloutHorizontalPadding * 2,
                height: contentHeight + TextAnnotation.calloutVerticalPadding * 2
            )
        } else {
            fieldRect = NSRect(
                x: bottomLeft.x,
                y: bottomLeft.y,
                width: initialSize.width,
                height: contentHeight
            )
        }

        let field = EditableTextField(frame: fieldRect)
        field.font = font
        field.annotationFontName = fontName
        field.annotationColor = color
        field.hasStroke = hasStroke
        field.hasCallout = hasCallout
        field.calloutTip = calloutTip
        field.secondCalloutTip = secondCalloutTip
        field.rotation = rotation
        field.stringValue = initialText
        field.onCommit = { [weak self, weak field] text in
            self?.handleTextCommit(text: text, field: field)
        }
        field.onCancel = { [weak self, weak field] in
            self?.handleTextCancel(field: field)
        }
        field.onChange = { [weak self] in
            self?.needsDisplay = true
        }

        addSubview(field)
        activeTextField = field
        field.sizeToFitText()
        window?.makeFirstResponder(field)
        // Pre-select existing text directly on the cell editor.
        //
        // NEVER use `field.selectText(nil)` here — it internally calls
        // `makeFirstResponder` AGAIN on the field, which makes AppKit tear
        // down the just-built cell editor and rebuild it. Tearing it down
        // fires `controlTextDidEndEditing`, which our delegate treats as a
        // user commit and removes the field from the view hierarchy before
        // the user ever sees it. Reaching into `currentEditor()` and setting
        // `selectedRange` manipulates the same NSText proxy without going
        // back through the responder dance.
        if !initialText.isEmpty, let editor = field.currentEditor() {
            editor.selectedRange = NSRange(location: 0, length: (initialText as NSString).length)
        }
    }

    func handleTextCommit(text: String, field: EditableTextField?) {
        guard let field else { return }
        field.removeFromSuperview()
        if activeTextField === field { activeTextField = nil }
        if activeTool == .text {
            window?.makeFirstResponder(self)
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let wasReEdit = editingOriginalIndex != nil
        if !trimmed.isEmpty {
            let font = field.font ?? TextAnnotation.font(named: field.annotationFontName, size: currentFontSize)
            let newAnnotation = TextAnnotation(
                text: text,
                origin: field.annotationOrigin,
                color: field.annotationColor,
                fontSize: font.pointSize,
                fontName: field.annotationFontName,
                rotation: field.rotation,
                hasStroke: field.hasStroke,
                hasCallout: field.hasCallout,
                calloutTip: field.calloutTip,
                secondCalloutTip: field.secondCalloutTip
            )
            if let idx = editingOriginalIndex {
                let safeIdx = min(idx, annotations.count)
                annotations.insert(newAnnotation, at: safeIdx)
            } else {
                annotations.append(newAnnotation)
            }
        }
        editingOriginalAnnotation = nil
        editingOriginalIndex = nil
        // Net change happens whenever a new annotation was added OR a
        // re-edit was attempted (re-edit always replaces or removes the
        // original). A no-op fresh-create with empty text leaves state
        // untouched — drop the stash so the undo stack stays clean.
        if !trimmed.isEmpty || wasReEdit {
            commitPendingUndo()
        } else {
            discardPendingUndo()
        }
        needsDisplay = true
        refreshCursorAtCurrentLocation()
    }

    func handleTextCancel(field: EditableTextField?) {
        guard let field else { return }
        field.removeFromSuperview()
        if activeTextField === field { activeTextField = nil }
        if activeTool == .text {
            window?.makeFirstResponder(self)
        }

        if let original = editingOriginalAnnotation, let idx = editingOriginalIndex {
            let safeIdx = min(idx, annotations.count)
            annotations.insert(original, at: safeIdx)
        }
        editingOriginalAnnotation = nil
        editingOriginalIndex = nil
        // Cancel restores the pre-edit state; no net change → no undo entry.
        discardPendingUndo()
        needsDisplay = true
        refreshCursorAtCurrentLocation()
    }

    func rectFromTwoPoints(_ a: NSPoint, _ b: NSPoint) -> NSRect {
        NSRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(b.x - a.x),
            height: abs(b.y - a.y)
        )
    }

    func previewRoughStyle(for rect: NSRect) -> RoughShapeStyle {
        RoughShapeStyle.make(
            seed: shapeRoughSeed ?? Self.fallbackShapePreviewSeed,
            rect: rect,
            lineWidth: currentLineWidth
        )
    }

    func constrainedShapeEnd(
        from start: NSPoint,
        to end: NSPoint,
        tool: EditTool,
        modifiers: NSEvent.ModifierFlags
    ) -> NSPoint {
        guard modifiers
            .intersection(.deviceIndependentFlagsMask)
            .contains(.shift)
        else { return end }

        switch tool {
        case .line, .arrow:
            return axisLockedEnd(from: start, to: end)
        case .rectangle, .ellipse:
            return squareLockedEnd(from: start, to: end)
        default:
            return end
        }
    }

    func constrainsShapeWithShift(_ tool: EditTool) -> Bool {
        switch tool {
        case .line, .arrow, .rectangle, .ellipse:
            return true
        default:
            return false
        }
    }

    func axisLockedEnd(from start: NSPoint, to end: NSPoint) -> NSPoint {
        let dx = end.x - start.x
        let dy = end.y - start.y
        if abs(dx) >= abs(dy) {
            return NSPoint(x: end.x, y: start.y)
        }
        return NSPoint(x: start.x, y: end.y)
    }

    func squareLockedEnd(from start: NSPoint, to end: NSPoint) -> NSPoint {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let side = max(abs(dx), abs(dy))
        guard side > 0 else { return end }

        let xSign: CGFloat = dx < 0 ? -1 : 1
        let ySign: CGFloat = dy < 0 ? -1 : 1
        return NSPoint(
            x: start.x + side * xSign,
            y: start.y + side * ySign
        )
    }
}

#endif
