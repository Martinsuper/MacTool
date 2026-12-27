#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 EditWindowController 主体拆出的扩展（结构性拆分第二步）。
import AppKit
import Carbon
import QuartzCore
import UniformTypeIdentifiers

extension EditWindowController {
    func toolUsesPickedColorSwatch(_ tool: EditTool) -> Bool {
        switch tool {
        case .rectangle, .ellipse, .line, .arrow, .pen, .marker, .numbered, .text:
            return true
        default:
            return false
        }
    }

    func setShapeFillMode(_ mode: ShapeFillMode) {
        currentShapeFillMode = mode
        canvasView?.currentShapeFillMode = mode
        SCDefaults.lastShapeFillMode = mode
        canvasView?.mutateSelectedAnnotationAtomic { $0.withShapeFillMode(mode) }
    }

    func setShapeStrokeStyle(_ style: ShapeStrokeStyle) {
        currentShapeStrokeStyle = style
        canvasView?.currentShapeStrokeStyle = style
        SCDefaults.lastShapeStrokeStyle = style
        canvasView?.mutateSelectedAnnotationAtomic { $0.withShapeStrokeStyle(style) }
    }

    func setCurrentDrawingColor(_ color: NSColor) {
        currentColor = color
        canvasView?.currentColor = color
        if let hex = Self.hex(from: color) {
            SCDefaults.lastEditorColorHex = hex
        }
    }

    func setCurrentDrawingLineWidth(_ size: CGFloat) {
        currentLineWidth = size
        canvasView?.currentLineWidth = size
        SCDefaults.lastEditorLineWidth = Double(size)
    }

    func setCurrentNumberSize(_ size: CGFloat) {
        let clamped = min(max(size, CGFloat(SCDefaults.numberSizeMin)), CGFloat(SCDefaults.numberSizeMax))
        currentNumberSize = clamped
        canvasView?.currentNumberSize = clamped
        SCDefaults.lastNumberSize = Double(clamped)
    }

    func setCurrentMarkerColor(_ color: NSColor) {
        currentMarkerColor = color
        canvasView?.currentMarkerColor = color
        if let hex = Self.hex(from: color) {
            SCDefaults.lastMarkerColorHex = hex
        }
    }

    func setCurrentMarkerLineWidth(_ size: CGFloat) {
        let clamped = min(max(size, CGFloat(SCDefaults.editorLineWidthMin)), CGFloat(SCDefaults.markerLineWidthMax))
        currentMarkerLineWidth = clamped
        canvasView?.currentMarkerLineWidth = clamped
        SCDefaults.lastMarkerLineWidth = Double(clamped)
    }

    func setArrowStyle(_ style: ArrowStyle) {
        currentArrowStyle = style
        canvasView?.currentArrowStyle = style
        SCDefaults.lastArrowStyle = style
        canvasView?.mutateSelectedAnnotationAtomic { annotation in
            guard let arrow = annotation as? ArrowAnnotation else { return annotation }
            return arrow.withStyle(style)
        }
    }

    static func color(fromHex hex: String?) -> NSColor? {
        guard var trimmed = hex?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() else {
            return nil
        }
        if trimmed.hasPrefix("#") { trimmed.removeFirst() }
        guard trimmed.count == 6, let value = UInt32(trimmed, radix: 16) else { return nil }
        let r = CGFloat((value >> 16) & 0xFF) / 255.0
        let g = CGFloat((value >> 8) & 0xFF) / 255.0
        let b = CGFloat(value & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }

    static func hex(from color: NSColor) -> String? {
        guard let rgb = color.usingColorSpace(.sRGB) ?? color.usingColorSpace(.deviceRGB) else {
            return nil
        }
        let r = Int(round(max(0, min(1, rgb.redComponent)) * 255))
        let g = Int(round(max(0, min(1, rgb.greenComponent)) * 255))
        let b = Int(round(max(0, min(1, rgb.blueComponent)) * 255))
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    /// Trigger the system color sampler (loupe). The picked color's hex is
    /// copied to the clipboard and the color becomes the toolbar ink-bottle
    /// color for color-capable tools. It does not directly change the active
    /// tool color.
    func runColorPicker() {
        canvasView?.commitActiveTextEditing()
        ColorPickerRunner.shared.run(on: screen) { [weak self] swatchColor, _ in
            guard let self else { return }
            self.pickedColorSwatch = swatchColor
            if self.toolUsesPickedColorSwatch(self.activeTool) {
                self.showSubToolbar(for: self.activeTool)
            }
        }
    }

    func showInsertImageMenu() {
        guard importCoordinator.canBegin else {
            ScreenshotToast.show(message: L10n.imageImportInProgressWait, on: screen, duration: 0.9)
            bringEditorToFront()
            return
        }
        canvasView?.commitActiveTextEditing()
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(ClosureMenuItem(title: L10n.insertImageFromClipboard) { [weak self] in
            self?.insertImageFromClipboard()
        })
        let fileItem = ClosureMenuItem(title: L10n.insertImageFromFile) { [weak self] in
            self?.insertImageFromFile()
        }
        fileItem.setAccessibilityIdentifier("screenshot-insert-image-from-file")
        menu.addItem(fileItem)
        popUpToolbarMenu(menu, anchoredTo: .insertImage)
    }

    func insertImageFromClipboard() {
        guard let snapshot = ClipboardImageSource.snapshot() else {
            ScreenshotToast.show(message: L10n.insertImageNoClipboardImage, on: screen)
            bringEditorToFront()
            return
        }
        beginImageImport(source: snapshot.source, displayName: snapshot.displayName)
    }

    func insertImageFromFile() {
        canvasView?.commitActiveTextEditing()
        let panel = NSOpenPanel()
        panel.title = L10n.insertImageChooseFile
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]

        let completion: (NSApplication.ModalResponse) -> Void = { [weak self, panel] response in
            guard response == .OK, let url = panel.url else {
                self?.bringEditorToFront()
                return
            }
            // The panel is already closing. Only the URL crosses this boundary;
            // reading and decoding happen on the background pipeline.
            self?.beginImageImport(source: .fileURL(url), displayName: url.lastPathComponent)
        }

        if let hostWindow = hostSelectionView?.window {
            panel.beginSheetModal(for: hostWindow, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }

    /// Enters the in-progress state and captures the insertion point on the
    /// main thread. Only value-type sources cross into the background actor.
    func beginImageImport(source: ImageImportSource, displayName: String?) {
        guard let placement = canvasView?.captureInsertionPlacement() else { return }
        // Ask the coordinator before touching any controller state. A duplicate
        // trigger must not clear the placement owned by the in-flight import,
        // otherwise its late result would be dropped and the picture lost.
        guard importState.begin(
            canBegin: importCoordinator.canBegin,
            placement: placement,
            reducedMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        ) else {
            ScreenshotToast.show(message: L10n.imageImportInProgressWait, on: screen, duration: 0.9)
            bringEditorToFront()
            return
        }
        updateImportToolbarState()

        let onResult: (Result<DecodedImage, ImageImportError>) -> Void = { [weak self] result in
            guard let self else { return }
            self.finishImageImport(result: result, displayName: displayName)
        }
        let started = importCoordinator.begin(source: source, placement: placement, onResult: onResult)
        guard started else {
            // Unreachable in practice: canBegin was true above on this thread.
            // Never clear state here — an in-flight import may already own it.
            assertionFailure("Image import coordinator rejected a trigger after canBegin returned true")
            return
        }
    }

    func updateImportToolbarState() {
        toolbars.forEach {
            $0.setImporting(
                importState.isImporting,
                for: .insertImage,
                reducedMotion: importState.reducedMotion
            )
        }
    }

    /// Called on the main actor. The undo point is recorded against the
    /// current canvas, so annotations made during the import are preserved.
    func finishImageImport(result: Result<DecodedImage, ImageImportError>, displayName: String?) {
        guard let placement = importState.consumePlacement() else { return }
        updateImportToolbarState()
        switch result {
        case .success(let decoded):
            selectTool(.none)
            if canvasView?.insertDecodedImage(decoded, using: placement) != true {
                showImageImportFailure(displayName: displayName)
            }
            bringEditorToFront()
        case .failure(.cancelled):
            // User closed the editor: silent, no toast and no canvas access.
            break
        case .failure:
            showImageImportFailure(displayName: displayName)
            bringEditorToFront()
        }
    }

    func showImageImportFailure(displayName: String?) {
        let message: String
        if let displayName {
            message = String(format: L10n.imageImportFailed, ImageImportDisplayName.truncated(displayName))
        } else {
            message = L10n.insertImageClipboardImportFailed
        }
        ScreenshotToast.show(message: message, on: screen, duration: 2.6)
        PhotoImportInstrumentation.shared.record("image_import_failed")
    }

    func popUpToolbarMenu(_ menu: NSMenu, anchoredTo itemID: ToolbarItemID) {
        guard let hostSelectionView else { return }
        let anchor = toolbarItemFrameInHost(for: itemID) ?? NSRect(
            x: hostSelectionView.bounds.midX,
            y: hostSelectionView.bounds.midY,
            width: 1,
            height: 1
        )
        menu.popUp(
            positioning: nil,
            at: NSPoint(x: anchor.minX, y: anchor.maxY + 4),
            in: hostSelectionView
        )
        bringEditorToFront()
    }

    func toolbarItemFrameInHost(for itemID: ToolbarItemID) -> NSRect? {
        guard let hostSelectionView else { return nil }
        if moreToolbarView?.contains(itemID) == true, !isMoreOpen, let button = toolbarView?.moreButton {
            return button.convert(button.bounds, to: hostSelectionView)
        }
        for toolbar in toolbars {
            if let frame = toolbar.frame(for: itemID) {
                return toolbar.convert(frame, to: hostSelectionView)
            }
        }
        return nil
    }

    static let recentEmojiLimit = 10

    static let defaultRecentEmojiChoices = [
        "⭐️", "❤️", "👍", "👎", "🚀",
        "😀", "😂", "😍", "🔥", "✅"
    ]

    static let emojiPickerChoices = [
        "😀", "😄", "😂", "🤣", "😍", "🤔", "😎", "🤯", "😱",
        "😤", "🥳", "🤡", "💩", "👻", "🤖", "👽", "😈",
        "🙈", "🙉", "🙊", "💪", "👏", "🙌", "🤝", "🫡",
        "⭐️", "❤️", "👍", "👎", "🚀", "✅", "❌", "⚠️", "❓",
        "🔥", "✨", "🎉", "💡", "📌", "🚩", "☝️"
    ]

    static func recentEmojiChoices(from stored: [String]) -> [String] {
        var result: [String] = []
        for emoji in stored + defaultRecentEmojiChoices {
            guard !emoji.isEmpty, !result.contains(emoji) else { continue }
            result.append(emoji)
            if result.count == recentEmojiLimit { break }
        }
        return result
    }

    func cancelActiveColorSampler() {
        ColorPickerRunner.shared.cancel()
    }

    func confirmFromKeyboard() {
        guard !isWaitingForWindowCaptureOutput else { return }
        // The clipboard hotkey during auto-scroll stops scrolling and moves to
        // crop mode; during crop mode it confirms the crop. It must not copy to
        // the clipboard until the user is actually in the editor.
        if isScrollCaptureFinalizing {
            return
        }
        if isScrollCapturing {
            stopScrollCapture()
            return
        }
        if isCropping {
            confirmCrop()
            return
        }
        confirm()
    }

    @discardableResult
    func pinFromKeyboard() -> Bool {
        guard !isWaitingForWindowCaptureOutput else { return true }
        guard !isScrollCaptureBusy, !isCropping else { return false }
        pin()
        return true
    }

    /// Called by the overlay's local mouse monitor before AppKit dispatches a
    /// left click. This lets the editor preserve the selection's established
    /// double-click-to-copy gesture even while the annotation canvas owns the
    /// event.
    func handleCanvasConfirmDoubleClick(_ event: NSEvent) -> Bool {
        guard let canvasView, let hostSelectionView else { return false }

        guard !isScrollCaptureBusy,
              !isCropping,
              event.modifierFlags.isDisjoint(with: [.command, .shift]),
              hostSelectionView.selectionLocked,
              hostSelectionView.selectionInteractionEnabled,
              event.window === hostSelectionView.window
        else {
            canvasView.discardPotentialConfirmDoubleClick()
            return false
        }

        let canvasPoint = canvasView.convert(event.locationInWindow, from: nil)
        guard canvasView.visibleRect.contains(canvasPoint) else {
            canvasView.discardPotentialConfirmDoubleClick()
            return false
        }

        if event.clickCount >= 2 {
            return canvasView.handlePotentialConfirmDoubleClick(
                clickCount: event.clickCount,
                at: canvasPoint
            )
        }

        guard event.clickCount == 1 else {
            canvasView.discardPotentialConfirmDoubleClick()
            return false
        }

        let hostPoint = hostSelectionView.convert(event.locationInWindow, from: nil)
        let hitView = hostSelectionView.hitTest(hostPoint)
        let isEditorSurface = hitView === hostSelectionView
            || hitView === canvasView
            || hitView?.isDescendant(of: canvasView) == true
        guard isEditorSurface else {
            canvasView.discardPotentialConfirmDoubleClick()
            return false
        }

        return canvasView.handlePotentialConfirmDoubleClick(
            clickCount: event.clickCount,
            at: canvasPoint
        )
    }

    /// Save-to-file (⌘S) entry point — mirrors `confirmFromKeyboard`'s phased
    /// behavior so the hotkey works regardless of which stage the editor is in.
    func saveFromKeyboard() {
        guard !isWaitingForWindowCaptureOutput else { return }
        if isScrollCaptureFinalizing {
            return
        }
        if isScrollCapturing {
            stopScrollCapture()
            return
        }
        if isCropping {
            confirmCrop()
            return
        }
        save()
    }

    func confirmCropFromKeyboard(for event: NSEvent) -> Bool {
        guard isCropping else { return false }
        let blockedModifiers: NSEvent.ModifierFlags = [.command, .control, .option]
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard modifiers.isDisjoint(with: blockedModifiers) else { return false }

        switch Int(event.keyCode) {
        case kVK_Return, kVK_ANSI_KeypadEnter:
            confirmCrop()
            return true
        default:
            return false
        }
    }

    func undoFromKeyboard(for event: NSEvent) -> Bool {
        guard !isScrollCaptureBusy, !isCropping else { return false }
        return canvasView?.undoFromKeyboard(for: event) ?? false
    }

    func redoFromKeyboard(for event: NSEvent) -> Bool {
        guard !isScrollCaptureBusy, !isCropping else { return false }
        return canvasView?.redoFromKeyboard(for: event) ?? false
    }

    func handleAnnotationClipboardShortcutFromKeyboard(for event: NSEvent) -> Bool {
        guard !isScrollCaptureBusy, !isCropping else { return false }
        return canvasView?.handleAnnotationClipboardShortcutFromKeyboard(for: event) ?? false
    }

    func nudgeSelectedAnnotationFromKeyboard(for event: NSEvent) -> Bool {
        guard !isScrollCaptureBusy, !isCropping else { return false }
        return canvasView?.nudgeSelectedAnnotationFromKeyboard(for: event) ?? false
    }

    func deleteSelectedAnnotationFromKeyboard(for event: NSEvent) -> Bool {
        guard !isScrollCaptureBusy, !isCropping else { return false }
        return canvasView?.deleteSelectedAnnotationFromKeyboard(for: event) ?? false
    }

    func handleEditorShortcutFromKeyboard(for event: NSEvent) -> Bool {
        guard !isScrollCaptureBusy, !isCropping else { return false }
        guard let shortcut = EditorShortcutRegistry.action(matching: event) else { return false }

        switch shortcut {
        case .select:
            selectTool(.none)
        case .shapeFill:
            return toggleShapeFillFromKeyboard()
        case .toolbar(let item):
            // Holding a tool key selects it once rather than repeatedly
            // toggling it as macOS generates key-repeat events.
            if event.isARepeat, item.editTool != nil { return true }
            return performToolbarItem(item, togglesSelectedTool: true)
        }
        return true
    }

    func toggleShapeFillFromKeyboard() -> Bool {
        guard activeTool == .rectangle || activeTool == .ellipse else { return false }
        let nextMode: ShapeFillMode
        switch currentShapeFillMode {
        case .none:
            nextMode = .opaque
        case .opaque:
            nextMode = .translucent
        case .translucent:
            nextMode = .none
        }
        setShapeFillMode(nextMode)
        showSubToolbar(for: activeTool)
        return true
    }

    func confirm() {
        guard !deferUntilWindowCaptureReady(.confirm) else { return }
        canvasView?.commitActiveTextEditing()
        guard let finalImage = currentCompositeImage() else {
            tearDown()
            onComplete(nil)
            requestFocusReturn()
            return
        }
        tearDown()
        onComplete(finalImage)
        requestFocusReturn()
    }

    func requestFocusReturn() {
        onRequestFocusReturn?()
    }

    func tearDown() {
        // First: invalidate any in-flight import so a late decode cannot touch
        // a canvas or toolbar that is about to be destroyed (AC4).
        importCoordinator.cancelForTearDown()
        importState.finish()
        finishBeautifyShadowSizeAdjustment(repositionChrome: false)
        detachWindowCapturePreparation()
        pendingWindowCaptureAction = nil
        if let alert = windowCaptureWaitAlert {
            windowCaptureWaitAlert = nil
            alert.window.sheetParent?.endSheet(alert.window, returnCode: .cancel)
        }
        moveSelectionStartRect = nil
        dismissQRCodeOverlay()
        cancelActiveColorSampler()
        isScrollCapturing = false
        isScrollCaptureFinalizing = false
        autoScroller?.stop()
        autoScroller = nil
        stopManualScrollCapture()
        removeScrollCaptureKeyMonitor()
        scrollCapturer = nil
        isCropping = false
        scrollCropView?.removeFromSuperview()
        scrollCropView = nil
        scrollCropControlWindow?.dismiss()
        scrollCropControlWindow = nil
        scrollCaptureControlWindow?.dismiss()
        scrollCaptureControlWindow = nil
        scrollPreviewWindow?.dismiss()
        scrollPreviewWindow = nil
        scrollCaptureHintWindow?.dismiss()
        scrollCaptureHintWindow = nil
        hostSelectionView?.window?.ignoresMouseEvents = false
        canvasScrollView?.removeFromSuperview()
        canvasScrollView = nil
        canvasView?.discardPotentialConfirmDoubleClick()
        canvasView = nil
        selectionChromeOverlay?.removeFromSuperview()
        selectionChromeOverlay = nil
        hostSelectionView?.annotationToolActive = false
        hostSelectionView?.selectionInteractionEnabled = true
        hostSelectionView?.scrollCaptureActive = false
        toolbars.forEach { $0.isHidden = false; $0.removeFromSuperview() }
        toolbarView = nil
        sideToolbarView = nil
        moreToolbarView = nil
        hostSelectionView?.toolbarFrames = []
        dismissEmojiPopover()
        dismissBeautifyPresetPopover()
        subToolbarView?.removeFromSuperview()
        subToolbarView = nil
        beautifySubToolbarView?.removeFromSuperview()
        beautifySubToolbarView = nil
        isBeautifyActive = false
    }

    func bringEditorToFront() {
        guard let hostWindow = hostSelectionView?.window else { return }
        // A toolbar menu action may have just opened a file sheet. Restoring
        // canvas focus here would steal its keyboard shortcuts and text input.
        if let sheet = hostWindow.attachedSheet {
            NSApp.activate(ignoringOtherApps: true)
            sheet.makeKeyAndOrderFront(nil)
            return
        }
        if keepsHostWindowAcrossSpaces {
            hostWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        } else {
            hostWindow.collectionBehavior = []
        }
        NSApp.activate(ignoringOtherApps: true)
        hostWindow.makeKeyAndOrderFront(nil)
        if activeTool == .none, canvasView?.hasPreviewImage != true {
            hostWindow.makeFirstResponder(hostSelectionView)
        } else {
            hostWindow.makeFirstResponder(canvasView)
        }
    }

    func restorableState() -> RestorableState? {
        guard let canvasView else { return nil }
        return RestorableState(
            canvasState: canvasView.restorableState(),
            beautifyState: BeautifyState(
                isActive: isBeautifyActive,
                presetID: currentBeautifyPreset?.id,
                shadowSize: currentBeautifyShadowSize
            ),
            overrideBaseImageCropRect: overrideBaseImageCropRect,
            overrideBaseImage: overrideBaseImage,
            selectionRect: selectionRect,
            selectionViewRect: selectionViewRect,
            captureRect: captureRect,
            selectionAdjustmentBounds: hostSelectionView?.selectionAdjustmentBounds,
            windowCapturePreparation: windowCapturePreparation
        )
    }

    func restoreState(_ state: RestorableState) {
        overrideBaseImage = state.overrideBaseImage
        overrideBaseImageCropRect = state.overrideBaseImageCropRect
        croppedOverrideBaseImage = state.overrideBaseImage
        canvasView?.overrideBaseImage = state.overrideBaseImage
        selectionRect = state.selectionRect
        selectionViewRect = state.selectionViewRect
        captureRect = state.captureRect
        hostSelectionView?.updateSelectionRect(selectionViewRect)
        hostSelectionView?.selectionAdjustmentBounds = state.selectionAdjustmentBounds
        if let overrideBaseImage,
           let cropRect = state.overrideBaseImageCropRect {
            overrideBaseImageCropRect = cropRect
            croppedOverrideBaseImage = FixedImageCropRenderer.crop(
                overrideBaseImage,
                to: cropRect
            ) ?? overrideBaseImage
            canvasView?.overrideBaseImage = effectiveOverrideBaseImage
            let canvasSize = canvasContentSize(for: selectionViewRect.size)
            canvasView?.updateViewportSize(canvasSize)
            beautifyContainerView?.canvasSizeDidChange()
        }
        if state.beautifyState.isActive {
            applyBeautifyState(state.beautifyState)
        } else if isBeautifyActive {
            deactivateBeautify()
        }
        canvasView?.restoreState(state.canvasState)
        canvasView?.captureRect = captureRect
        if let image = canvasView?.resolveBaseImageForEditing(), let rotation = canvasView?.imageRotation {
            hostSelectionView?.selectionSizeLabelOverride = Self.sizeLabelText(for: rotation.orientedSize(image.size))
        }
        beautifyContainerView?.canvasSizeDidChange()
        updateCanvasFrameForBeautify()
        repositionFloatingChrome()
        updateCanvasScrollAvailability()
        updateEditorInteractionState()
        updateHistoryButtons(canUndo: canvasView?.canUndo == true, canRedo: canvasView?.canRedo == true)
        attachWindowCapturePreparation(state.windowCapturePreparation)
    }

    func applyBeautifyState(_ state: BeautifyState) {
        guard let canvasView, let container = beautifyContainerView else { return }
        let preset = BeautifyPreset.preset(forID: state.presetID) ?? .defaultPreset

        canvasView.beautifyCornerRadius = isWindowCapture ? nil : BeautifyRenderer.innerCornerRadius
        if canvasView.previewImage == nil, canvasView.externalBaseImage == nil {
            canvasView.externalBaseImage = windowShapedBaseImage(
                from: canvasView.resolveBaseImageForEditing()
            )
        }

        currentBeautifyPreset = preset
        currentBeautifyShadowSize = state.shadowSize
        if preset.isWallpaper {
            container.wallpaperImage = nil
            loadBeautifyWallpaper(presetID: preset.id)
        }
        container.setBeautify(preset: preset)
        container.setShadowSize(state.shadowSize)
        isBeautifyActive = true
        toolbars.forEach { $0.setBeautifyActive(true) }
        showBeautifySubToolbar(selecting: preset)
    }

    func currentCompositeImage() -> NSImage? {
        var fallbackBaseImage: NSImage?
        if canvasView?.hasPreviewImage == true {
            fallbackBaseImage = nil
        } else if let effectiveOverrideBaseImage {
            fallbackBaseImage = effectiveOverrideBaseImage
        } else if isWindowCapture, let windowBaseImage {
            fallbackBaseImage = windowBaseImage
        } else if let snapshot = preSnapshot {
            fallbackBaseImage = ScreenCapturer.crop(from: snapshot, captureRect: captureRect, screen: screen)
        } else {
            fallbackBaseImage = ScreenCapturer.capture(rect: captureRect, screen: screen)
        }

        if canvasView?.hasPreviewImage != true {
            fallbackBaseImage = windowShapedBaseImage(from: fallbackBaseImage)
        }

        let annotationClipMask = isWindowCapture && canvasView?.hasPreviewImage != true
            ? fallbackBaseImage
            : nil

        guard let composite = canvasView?.compositeImage(
            fallbackBaseImage: fallbackBaseImage,
            beautifyPreset: currentBeautifyPreset,
            beautifyShadowSize: currentBeautifyShadowSize,
            wallpaperImage: isBeautifyActive ? beautifyContainerView?.wallpaperImage : nil,
            annotationClipMask: annotationClipMask,
            beautifyInnerClipRadius: isBeautifyActive && isWindowCapture ? nil : BeautifyRenderer.innerCornerRadius
        ) else { return nil }

        // Window captures get rounded corners — and, when enabled, a
        // macOS-style drop shadow — mimicking the system's native window
        // screenshots. Skipped while beautify is active (beautify supplies its
        // own card styling) and for scroll-capture stitched results.
        guard isWindowCapture, !isBeautifyActive, canvasView?.hasPreviewImage != true else {
            return composite
        }

        let rounded = windowBaseImage == nil ? WindowEffects.roundedCorners(composite) : composite
        guard SCDefaults.windowShadowEnabled else { return rounded }
        return WindowEffects.withShadow(rounded, size: CGFloat(SCDefaults.windowShadowSize))
    }

    func orientedBaseImageForOutput() -> NSImage? {
        guard let canvasView, let image = canvasView.resolveBaseImageForEditing() else { return nil }
        return canvasView.imageRotation.render(image)
    }

    func windowShapedBaseImage(from image: NSImage?) -> NSImage? {
        guard let image else { return nil }
        guard isWindowCapture, canvasView?.hasPreviewImage != true else { return image }
        return windowBaseImage ?? WindowEffects.roundedCorners(image)
    }

    /// While scroll capture runs capcap is deactivated, so a local key monitor
    /// would not fire. In automatic mode the event tap in `AutoScroller` is
    /// the primary path; this global monitor also covers manual mode.
    func installScrollCaptureKeyMonitor() {
        removeScrollCaptureKeyMonitor()
        scrollCaptureKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] _ in
            guard let self, self.isScrollCapturing else { return }
            self.stopScrollCapture()
        }
    }

    func removeScrollCaptureKeyMonitor() {
        if let scrollCaptureKeyMonitor {
            NSEvent.removeMonitor(scrollCaptureKeyMonitor)
            self.scrollCaptureKeyMonitor = nil
        }
    }

    func updateScrollPreview(_ image: NSImage) {
        guard isScrollCapturing else { return }
        if scrollPreviewWindow == nil {
            scrollPreviewWindow = ScrollPreviewWindow()
        }
        scrollPreviewWindow?.updatePreview(image, anchorRect: selectionRect)
    }

    func showScrollCaptureControl() {
        guard
            let hostSelectionView,
            let hostWindow = hostSelectionView.window,
            let frameInSelectionView = toolbarItemFrameInHost(for: .scrollCapture)
        else {
            return
        }

        let frameInWindow = hostSelectionView.convert(frameInSelectionView, to: nil)
        let frameOnScreen = hostWindow.convertToScreen(frameInWindow)

        let controlWindow = ScrollCaptureControlWindow(buttonFrame: frameOnScreen) { [weak self] in
            self?.toggleScrollCapture()
        }
        scrollCaptureControlWindow = controlWindow
        controlWindow.orderFrontRegardless()
    }

    func updateEditorInteractionState() {
        let hasPreview = canvasView?.hasPreviewImage == true
        let hasFixedImage = overrideBaseImage != nil
        let isBlocked = isScrollCaptureBusy || isCropping
        // Once the editor is up, the canvas owns clicks inside the selection
        // rect for the entire session — drawing tools, adjust-mode handles,
        // and dragging existing annotations all go through it. The legacy
        // "click inside the selection moves the whole rect" gesture has
        // moved to a dedicated toolbar handle so adjust-mode clicks on
        // empty canvas don't get hijacked.
        // When beautify is on, handle hits go through `selectionChromeOverlay`
        // (which sits above the canvas); the SelectionView itself stays
        // available for any clicks that fall outside the gradient frame so the
        // user can still adjust the selection.
        hostSelectionView?.annotationToolActive = !isBlocked
        hostSelectionView?.selectionInteractionEnabled = !(isBlocked || hasPreview)
        canvasScrollView?.isInteractionEnabled = (activeTool != .none) || hasPreview || hasFixedImage || isBeautifyActive
        updateSelectionChromePresentation()
        hostSelectionView?.needsDisplay = true
    }

    func toggleMore() {
        if dismissMore() { return }
        guard let hostSelectionView, let grid = moreToolbarView, !isWaitingForWindowCaptureOutput else { return }
        dismissEmojiPopover()
        dismissBeautifyPresetPopover()
        subToolbarView?.isHidden = true
        beautifySubToolbarView?.isHidden = true
        hostSelectionView.addSubview(grid)
        toolbarView?.moreButton?.isSelected = true
        repositionFloatingChrome()
    }

    @discardableResult
    func dismissMore() -> Bool {
        guard isMoreOpen else { return false }
        moreToolbarView?.removeFromSuperview()
        toolbarView?.moreButton?.isSelected = false
        subToolbarView?.isHidden = false
        beautifySubToolbarView?.isHidden = false
        repositionFloatingChrome()
        return true
    }

    func dismissMoreIfOutside(_ event: NSEvent) {
        guard isMoreOpen, let host = hostSelectionView else { return }
        let point = host.convert(event.locationInWindow, from: nil)
        if event.window === host.window, toolbars.contains(where: { $0.frame.contains(point) }) { return }
        dismissMore()
    }

    private var accessoryHeight: CGFloat {
        if isMoreOpen, let grid = moreToolbarView { return grid.preferredSize.height + 4 }
        let toolHeight = subToolbarView.map { $0.frame.height + 4 } ?? 0
        let beautifyHeight = beautifySubToolbarView.map { $0.frame.height + 4 } ?? 0
        return toolHeight + beautifyHeight
    }

    func toolbarRect(in bounds: NSRect, size: NSSize) -> NSRect {
        EditorToolbarPlacement.primaryToolbarRect(
            referenceRect: outerVisualRect(in: bounds),
            in: bounds,
            size: size,
            topSafeInset: screen.safeAreaInsets.top,
            accessoryHeight: accessoryHeight
        )
    }

    /// Frame for the vertical side toolbar. Prefers the right of the
    /// selection, flips to the left when there's no room, and aligns its
    /// bottom edge with the selection.
    ///
    /// `avoiding` is the primary toolbar's frame, when it exists. The two
    /// bars are positioned independently against their own preferred
    /// anchors, so for a small selection near a screen edge the side
    /// toolbar can dip into the horizontal bar's row. When that happens we
    /// slide the side toolbar clear of the primary toolbar's band.
    func sideToolbarRect(
        in bounds: NSRect,
        size: NSSize,
        avoiding primaryFrame: NSRect? = nil
    ) -> NSRect {
        EditorToolbarPlacement.sideToolbarRect(
            referenceRect: outerVisualRect(in: bounds),
            in: bounds,
            size: size,
            avoiding: primaryFrame
        )
    }

    func subToolbarRect(
        width: CGFloat,
        height: CGFloat,
        toolbarFrame: NSRect,
        in bounds: NSRect,
        offset: CGFloat = 0
    ) -> NSRect {
        let margin: CGFloat = 8
        let active = ToolbarItemID.allCases.first { $0.editTool == activeTool }
        let useMore = isMoreOpen || active.map { moreToolbarView?.contains($0) == true } == true
        let anchor = useMore ? toolbarView?.moreButton?.frame : active.flatMap { toolbarView?.frame(for: $0) }
        let center = anchor.map { toolbarFrame.minX + $0.midX } ?? toolbarFrame.midX
        let x = clampedX(center - width / 2, width: width, in: bounds, margin: margin)
        let above = toolbarFrame.midY > outerVisualRect(in: bounds).midY
        let proposed = above ? toolbarFrame.maxY + 4 + offset : toolbarFrame.minY - height - 4 - offset
        let y = max(bounds.minY + margin, min(proposed, bounds.maxY - screen.safeAreaInsets.top - height - margin))

        return NSRect(x: x, y: y, width: width, height: height)
    }

    func clampedX(_ proposedX: CGFloat, width: CGFloat, in bounds: NSRect, margin: CGFloat) -> CGFloat {
        max(margin, min(bounds.maxX - width - margin, proposedX))
    }

    func styleFloatingHUD(_ view: NSView) {
        view.wantsLayer = true
        view.layer?.shadowColor = NSColor.black.cgColor
        view.layer?.shadowOpacity = 0.25
        view.layer?.shadowRadius = 10
        view.layer?.shadowOffset = CGSize(width: 0, height: -2)
    }
}

#endif
