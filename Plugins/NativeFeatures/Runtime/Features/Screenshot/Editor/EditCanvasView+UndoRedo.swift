#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 EditCanvasView 主体拆出的扩展（结构性拆分）。
import AppKit

extension EditCanvasView {
    // MARK: - Undo / Redo

    struct RestorableState {
        let annotations: [Annotation]
        let numberCounter: Int
        let selectedIndexes: Set<Int>
        let primarySelectedIndex: Int?
        let undoStack: [EditorSnapshot]
        let redoStack: [EditorSnapshot]
        let previewImage: NSImage?
        let imageRotation: ImageRotation
        let canvasSize: NSSize
        let presentationScale: CGFloat
    }

    /// History snapshot. Annotations are value-typed (struct) so a plain
    /// array copy is a deep copy of the editor's logical state. The number
    /// counter is included so undo/redo also restores the next-badge value.
    struct EditorSnapshot {
        let annotations: [Annotation]
        let numberCounter: Int
        let imageRotation: ImageRotation
    }

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    func currentSnapshot() -> EditorSnapshot {
        EditorSnapshot(annotations: annotations, numberCounter: numberCounter, imageRotation: imageRotation)
    }

    func restorableState() -> RestorableState {
        activeTextField?.commit()
        return RestorableState(
            annotations: annotations,
            numberCounter: numberCounter,
            selectedIndexes: selectedIndexes,
            primarySelectedIndex: primarySelectedIndex,
            undoStack: undoStack,
            redoStack: redoStack,
            previewImage: previewImage,
            imageRotation: imageRotation,
            canvasSize: bounds.size,
            presentationScale: presentationScale
        )
    }

    func restoreState(_ state: RestorableState) {
        cancelInFlightInteraction()
        previewImage = state.previewImage
        frameRotation = 0
        presentationScale = 1
        setFrameSize(state.canvasSize)
        setBoundsSize(state.canvasSize)
        imageRotation = state.imageRotation
        setPresentationScale(state.presentationScale)
        annotations = state.annotations
        numberCounter = state.numberCounter
        undoStack = state.undoStack
        redoStack = state.redoStack
        setSelectedIndexes(state.selectedIndexes, primary: state.primarySelectedIndex)
        needsDisplay = true
        notifyHistoryStateChanged()
        refreshCursorAtCurrentLocation()
    }

    /// Tracks a possible confirm double-click before the click reaches the
    /// canvas. Returns `true` only for the second click after restoring the
    /// pre-gesture state.
    ///
    /// Existing text annotations keep their established double-click-to-edit
    /// behavior. Selection handles and action buttons also remain ordinary
    /// editor controls rather than screenshot-confirm targets.
    func handlePotentialConfirmDoubleClick(clickCount: Int, at point: NSPoint) -> Bool {
        if clickCount == 1 {
            confirmDoubleClickBaseline = nil
            guard activeTextField == nil,
                  hitTestSelectionHandle(at: point) == nil,
                  hitTestSelectionAction(at: point) == nil
            else {
                return false
            }
            if let index = hitTestAnnotation(at: point),
               annotations[index] is TextAnnotation {
                return false
            }
            confirmDoubleClickBaseline = restorableState()
            return false
        }

        guard clickCount >= 2, let baseline = confirmDoubleClickBaseline else {
            return false
        }
        confirmDoubleClickBaseline = nil
        restoreState(baseline)
        return true
    }

    func discardPotentialConfirmDoubleClick() {
        confirmDoubleClickBaseline = nil
    }

    func apply(_ snapshot: EditorSnapshot) {
        let rotationChanged = imageRotation != snapshot.imageRotation
        annotations = snapshot.annotations
        numberCounter = snapshot.numberCounter
        imageRotation = snapshot.imageRotation
        setSelectedIndexes(selectedIndexes, primary: primarySelectedIndex)
        if rotationChanged { onImageRotationChanged?() }
    }

    /// Push current state onto the undo stack and clear the redo stack.
    /// Call BEFORE any direct, instantaneous mutation (creation / deletion
    /// / text edit commit).
    func recordUndo() {
        undoStack.append(currentSnapshot())
        redoStack.removeAll()
        notifyHistoryStateChanged()
    }

    /// Stash current state for a drag-style operation. Pair with
    /// `commitPendingUndo()` (drag actually moved) or `discardPendingUndo()`
    /// (just a click / cancel).
    func captureUndoForPending() {
        pendingSnapshot = currentSnapshot()
    }

    func commitPendingUndo() {
        guard let snap = pendingSnapshot else { return }
        pendingSnapshot = nil
        undoStack.append(snap)
        redoStack.removeAll()
        notifyHistoryStateChanged()
    }

    func discardPendingUndo() {
        pendingSnapshot = nil
    }

    @discardableResult
    func undo() -> Bool {
        guard let prev = undoStack.popLast() else { return false }
        redoStack.append(currentSnapshot())
        apply(prev)
        needsDisplay = true
        notifyHistoryStateChanged()
        refreshCursorAtCurrentLocation()
        return true
    }

    @discardableResult
    func redo() -> Bool {
        guard let next = redoStack.popLast() else { return false }
        undoStack.append(currentSnapshot())
        apply(next)
        needsDisplay = true
        notifyHistoryStateChanged()
        refreshCursorAtCurrentLocation()
        return true
    }

    func notifyHistoryStateChanged() {
        onHistoryStateChanged?(canUndo, canRedo)
    }

    @discardableResult
    func deleteSelectedAnnotation() -> Bool {
        let indexes = validSelectedIndexes
        guard activeTextField == nil, !indexes.isEmpty else {
            return false
        }
        recordUndo()
        for idx in indexes.reversed() {
            annotations.remove(at: idx)
        }
        resetNumberCounterIfNumberAnnotationsAreGone()
        selectedIndex = nil
        needsDisplay = true
        refreshCursorAtCurrentLocation()
        return true
    }

    func deleteSelectedAnnotationFromKeyboard(for event: NSEvent) -> Bool {
        guard EditCanvasView.isSelectionDeleteKey(event) else { return false }
        return deleteSelectedAnnotation()
    }

    func nudgeSelectedAnnotationFromKeyboard(for event: NSEvent) -> Bool {
        let indexes = validSelectedIndexes
        guard
            activeTextField == nil,
            let displayDelta = EditCanvasView.selectionNudgeDelta(for: event),
            !indexes.isEmpty
        else {
            return false
        }
        let delta = imageRotation.documentDelta(fromDisplay: displayDelta)
        recordUndo()
        for idx in indexes {
            let annotation = annotations[idx]
            if let mosaic = annotation as? MosaicAnnotation {
                annotations[idx] = translatedMosaic(mosaic, by: delta)
            } else {
                annotations[idx] = annotation.translated(by: delta)
            }
        }
        needsDisplay = true
        refreshCursorAtCurrentLocation()
        return true
    }

    func undoFromKeyboard(for event: NSEvent) -> Bool {
        guard EditCanvasView.isUndoKey(event) else { return false }
        return undo()
    }

    func redoFromKeyboard(for event: NSEvent) -> Bool {
        guard EditCanvasView.isRedoKey(event) else { return false }
        return redo()
    }

    func handleAnnotationClipboardShortcutFromKeyboard(for event: NSEvent) -> Bool {
        guard let shortcut = EditCanvasView.commandShortcutCharacter(for: event) else { return false }
        switch shortcut {
        case "x":
            return cutSelectedAnnotation()
        case "c":
            return copySelectedAnnotation()
        case "v":
            return pasteCopiedAnnotation()
        case "a":
            return selectAllAnnotations()
        default:
            return false
        }
    }

    @discardableResult
    func copySelectedAnnotation() -> Bool {
        let indexes = validSelectedIndexes
        guard activeTextField == nil, !indexes.isEmpty else {
            return false
        }
        Self.annotationPasteboard = indexes.map { annotations[$0] }
        return true
    }

    @discardableResult
    func cutSelectedAnnotation() -> Bool {
        guard copySelectedAnnotation() else { return false }
        return deleteSelectedAnnotation()
    }

    @discardableResult
    func pasteCopiedAnnotation() -> Bool {
        let sources = Self.annotationPasteboard
        guard activeTextField == nil, !sources.isEmpty else {
            return false
        }
        let offset = pasteOffset(forPasting: sources)
        let pasted = sources.map { source in
            if let mosaic = source as? MosaicAnnotation {
                return translatedMosaic(mosaic, by: offset)
            }
            return source.translated(by: offset)
        }
        let firstNewIndex = annotations.count
        recordUndo()
        annotations.append(contentsOf: pasted)
        pasted.forEach(syncNumberCounterAfterAdding)
        setSelectedIndexes(Set(firstNewIndex..<annotations.count), primary: annotations.indices.last)
        needsDisplay = true
        refreshCursorAtCurrentLocation()
        return true
    }

    @discardableResult
    func selectAllAnnotations() -> Bool {
        guard activeTextField == nil, !annotations.isEmpty else {
            return false
        }
        setSelectedIndexes(Set(annotations.indices), primary: annotations.indices.last)
        refreshCursorAtCurrentLocation()
        return true
    }

    @discardableResult
    func insertEmoji(_ emoji: String) -> Bool {
        activeTextField?.commit()
        let rect = emojiRect(centeredAt: insertionCenter())
        recordUndo()
        annotations.append(EmojiAnnotation(emoji: emoji, rect: rect))
        selectedIndex = annotations.indices.last
        needsDisplay = true
        refreshCursorAtCurrentLocation()
        return true
    }

    @discardableResult
    func stampCurrentEmoji(at point: NSPoint) -> Bool {
        guard let currentEmoji else { return false }
        activeTextField?.commit()
        recordUndo()
        annotations.append(EmojiAnnotation(
            emoji: currentEmoji,
            rect: emojiRect(centeredAt: point)
        ))
        selectedIndex = annotations.indices.last
        emojiPreviewPoint = point
        needsDisplay = true
        refreshCursorAtCurrentLocation()
        return true
    }

    @discardableResult
    func insertImage(_ image: NSImage) -> Bool {
        activeTextField?.commit()
        let size = fittedInsertedImageSize(for: image)
        guard size.width > 0, size.height > 0 else { return false }
        let rect = insertionRect(size: size)
        recordUndo()
        annotations.append(ImageAnnotation(image: image, rect: rect, memoryLease: nil))
        selectedIndex = annotations.indices.last
        needsDisplay = true
        refreshCursorAtCurrentLocation()
        return true
    }

    /// Captures the insertion point once, on the main thread, at trigger time.
    /// Later scrolling, zooming or mouse movement cannot change it.
    func captureInsertionPlacement() -> EditorInsertionPlacement {
        let center = insertionCenter()
        return EditorInsertionPlacement(
            anchor: .point(CGPoint(x: center.x, y: center.y)),
            canvasBounds: bounds,
            imageRotation: imageRotation.degrees,
            geometryVersion: geometryVersion
        )
    }

    /// Atomic main-thread commit for a background-decoded image. Exactly one
    /// undo point is recorded, against the canvas as it is *now*, so work the
    /// user did while importing is preserved.
    @discardableResult
    func insertDecodedImage(_ decoded: DecodedImage, using placement: EditorInsertionPlacement) -> Bool {
        guard placement.geometryVersion == geometryVersion else { return false }
        let size = InsertionGeometry.fittedSize(for: decoded.image.size, canvasBounds: placement.canvasBounds)
        guard size.width > 0, size.height > 0 else { return false }
        let rect = InsertionGeometry.insertionRect(
            size: size,
            anchor: placement.anchor,
            canvasBounds: placement.canvasBounds,
            currentBounds: bounds
        )
        recordUndo()
        annotations.append(
            ImageAnnotation(
                image: decoded.image,
                rect: rect,
                memoryLease: decoded.memoryLease,
                readyImage: decoded.readyImage,
                displayPreview: decoded.displayPreview
            )
        )
        selectedIndex = annotations.indices.last
        needsDisplay = true
        refreshCursorAtCurrentLocation()
        return true
    }

    func fittedInsertedImageSize(for image: NSImage) -> NSSize {
        InsertionGeometry.fittedSize(for: image.size, canvasBounds: bounds)
    }

    func insertionRect(size: NSSize) -> NSRect {
        InsertionGeometry.insertionRect(
            size: size,
            anchor: .point(insertionCenter()),
            canvasBounds: bounds,
            currentBounds: bounds
        )
    }

    func emojiRect(centeredAt point: NSPoint) -> NSRect {
        let size = NSSize(width: 44, height: 44)
        return clampedInsertionRect(NSRect(
            x: point.x - size.width / 2,
            y: point.y - size.height / 2,
            width: size.width,
            height: size.height
        ))
    }

    func insertionCenter() -> NSPoint {
        if let cursorPoint = currentMousePointInCanvas(), bounds.contains(cursorPoint) {
            return cursorPoint
        }
        return NSPoint(x: bounds.midX, y: bounds.midY)
    }

    func clampedInsertionRect(_ rect: NSRect) -> NSRect {
        InsertionGeometry.clampedRect(rect, in: bounds)
    }
}

#endif
