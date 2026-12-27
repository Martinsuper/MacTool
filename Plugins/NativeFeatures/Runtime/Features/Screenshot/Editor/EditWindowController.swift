#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
// Classic screenshot module restored from v1.0.6. Structural split done:
// toolbar/sub-toolbar/HUD types live in Edit*.swift siblings and controller
// method groups in EditWindowController+*.swift extensions; this file keeps
// the class core (state + lifecycle + selection handling) and remains above
// the file-length baseline, hence the exemption below.
// swiftlint:disable file_length
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
import AppKit
import Carbon
import QuartzCore
import UniformTypeIdentifiers

enum EditorToolbarPlacement {
    static let edgeMargin: CGFloat = 8

    static func primaryToolbarRect(
        referenceRect: NSRect,
        in bounds: NSRect,
        size: NSSize,
        topSafeInset: CGFloat,
        accessoryHeight: CGFloat = 0
    ) -> NSRect {
        let width = size.width
        let height = size.height
        let margin = edgeMargin
        let minimumX = bounds.minX + margin
        let maximumX = bounds.maxX - width - margin
        let x = max(minimumX, min(maximumX, referenceRect.maxX - width))

        let minimumY = bounds.minY + margin
        let maximumY = bounds.maxY - max(0, topSafeInset) - height - margin
        // Move the entire stack together. When neither side fits, keep the
        // controls on screen and overlap the selection on the roomier side.
        let below = referenceRect.minY - margin - height
        let above = referenceRect.maxY + margin
        let roomBelow = below - minimumY
        let roomAbove = maximumY - above
        let y: CGFloat
        if roomBelow >= accessoryHeight || roomBelow >= roomAbove {
            y = min(maximumY, max(minimumY + accessoryHeight, below))
        } else {
            y = max(minimumY, min(above, maximumY - accessoryHeight))
        }

        return NSRect(x: x, y: y, width: width, height: height)
    }

    static func sideToolbarRect(
        referenceRect: NSRect,
        in bounds: NSRect,
        size: NSSize,
        avoiding primaryFrame: NSRect? = nil
    ) -> NSRect {
        let width = size.width
        let height = size.height
        let margin = edgeMargin

        let minimumX = bounds.minX + margin
        let maximumX = bounds.maxX - width - margin
        var x = referenceRect.maxX + margin
        if x + width > bounds.maxX - margin {
            x = referenceRect.minX - width - margin
        }
        x = max(minimumX, min(maximumX, x))

        let minimumY = bounds.minY + margin
        let maximumY = bounds.maxY - height - margin
        var y = max(minimumY, min(maximumY, referenceRect.minY))

        var rect = NSRect(x: x, y: y, width: width, height: height)

        if let primary = primaryFrame, rect.intersects(primary) {
            // Try to sit fully above the primary toolbar's band; fall back
            // to below it when there isn't enough headroom.
            let above = primary.maxY + margin
            if above + height <= bounds.maxY - margin {
                y = above
            } else {
                y = max(minimumY, primary.minY - margin - height)
            }
            rect.origin.y = y
        }

        return rect
    }
}

struct FixedImageCropGeometry {
    static func adjustedSourceRect(
        _ sourceRect: NSRect,
        from oldViewport: NSRect,
        to newViewport: NSRect,
        imageBounds: NSRect
    ) -> NSRect {
        guard oldViewport.width > 0, oldViewport.height > 0,
              sourceRect.width > 0, sourceRect.height > 0,
              imageBounds.width > 0, imageBounds.height > 0
        else { return sourceRect }

        let scaleX = sourceRect.width / oldViewport.width
        let scaleY = sourceRect.height / oldViewport.height
        let proposed = NSRect(
            x: sourceRect.minX + (newViewport.minX - oldViewport.minX) * scaleX,
            y: sourceRect.minY + (newViewport.minY - oldViewport.minY) * scaleY,
            width: sourceRect.width + (newViewport.width - oldViewport.width) * scaleX,
            height: sourceRect.height + (newViewport.height - oldViewport.height) * scaleY
        ).standardized
        let clipped = proposed.intersection(imageBounds)
        guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else {
            return sourceRect
        }
        return clipped
    }
}

enum FixedImageCropRenderer {
    static func crop(_ image: NSImage, to sourceRect: NSRect) -> NSImage? {
        let imageBounds = NSRect(origin: .zero, size: image.size)
        let clipped = sourceRect.standardized.intersection(imageBounds)
        guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else { return nil }
        if clipped.equalTo(imageBounds) {
            return image
        }

        guard let cgImage = image.cgImagePreservingBacking() else { return nil }
        let scaleX = CGFloat(cgImage.width) / imageBounds.width
        let scaleY = CGFloat(cgImage.height) / imageBounds.height
        let pixelsWide = max(1, Int(round(clipped.width * scaleX)))
        let pixelsHigh = max(1, Int(round(clipped.height * scaleY)))
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelsWide,
            pixelsHigh: pixelsHigh,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let graphicsContext = NSGraphicsContext(bitmapImageRep: bitmap) else {
            return nil
        }
        bitmap.size = clipped.size

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsContext
        graphicsContext.imageInterpolation = .none
        image.draw(
            in: NSRect(origin: .zero, size: clipped.size),
            from: clipped,
            operation: .copy,
            fraction: 1
        )
        graphicsContext.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()

        let result = NSImage(size: clipped.size)
        result.addRepresentation(bitmap)
        return result
    }
}

@MainActor
class EditWindowController { // swiftlint:disable:this type_body_length
    var canvasView: EditCanvasView?
    var beautifyContainerView: BeautifyContainerView?
    var canvasScrollView: EditorScrollView?
    var selectionChromeOverlay: SelectionChromeOverlay?
    weak var hostSelectionView: SelectionView?
    var toolbarView: EditorToolbarView?
    /// Optional vertical toolbar on the left/right of the selection. Created
    /// only when the user has assigned tools to it in settings.
    var sideToolbarView: EditorToolbarView?
    // Keep the detached grid alive so undo, import and capture availability
    // continue to update while it is closed.
    var moreToolbarView: EditorToolbarView?
    var isMoreOpen: Bool { moreToolbarView?.superview != nil }

    // Trigger-time image import state (PASI-158). The coordinator owns the
    // single task; the controller only drives toolbar UI and canvas commits.
    let importCoordinator = EditorImageImportCoordinator()
    var importState = EditorImageImportState()

    var subToolbarView: NSView?
    var qrCodeOverlayView: QRCodeChoiceOverlayView?
    var qrCodeDetectionGeneration = 0
    var captureRect: CGRect
    var screen: NSScreen
    var selectionRect: NSRect
    var selectionViewRect: NSRect
    let onComplete: (NSImage?) -> Void
    let onRecordingSelection: ((NSRect, NSScreen) -> Void)?
    let onRequestFocusReturn: (() -> Void)?
    var activeTool: EditTool = .none
    var beautifySubToolbarView: BeautifySubToolbar?
    var isBeautifyActive: Bool = false
    var currentBeautifyPreset: BeautifyPreset?
    var currentBeautifyShadowSize: CGFloat = CGFloat(SCDefaults.lastBeautifyShadowSize)
    var isAdjustingBeautifyShadowSize = false

    /// True when the capture came from clicking a single window (not a free
    /// drag). Drives the rounded-corner + drop-shadow effect on the final
    /// output. Cleared by OverlayWindowController if the user resizes the
    /// selection, since the rect no longer matches the window.
    var isWindowCapture: Bool = false

    // Pre-captured screen snapshot (preserves transient menus/popups)
    let preSnapshot: CGImage?

    /// Image-edit mode: when set, this image replaces the screen-capture
    /// pipeline as the editor's base image (no live capture, no preSnapshot
    /// crop). Also disables scroll capture, which is a screen-only concept.
    var overrideBaseImage: NSImage?
    var overrideBaseImageCropRect: NSRect?
    var croppedOverrideBaseImage: NSImage?

    /// Single-window capture with the WindowServer's real alpha silhouette.
    /// Used as the base image and annotation clip mask for clicked-window
    /// captures so the final corners match the system window exactly.
    var windowBaseImage: NSImage?
    var windowCapturePreparation: WindowCapturePreparation?
    var windowCaptureObserver: UUID?
    var pendingWindowCaptureAction: ToolbarItemID?
    var windowCaptureWaitAlert: NSAlert?

    var isPreparingWindowCapture: Bool {
        windowCapturePreparation?.isComplete == false
    }

    var isWaitingForWindowCaptureOutput: Bool { windowCaptureWaitAlert != nil }
    let keepsHostWindowAcrossSpaces: Bool

    // Scroll capture state
    var scrollCapturer: ScrollCapturer?
    var isScrollCapturing = false
    var isScrollCaptureFinalizing = false
    var scrollCaptureControlWindow: ScrollCaptureControlWindow?
    var scrollPreviewWindow: ScrollPreviewWindow?
    /// Persistent finish hint shown inside the selection during scroll
    /// capture. Excluded from the capture so it never appears in
    /// the stitched long screenshot.
    var scrollCaptureHintWindow: ScrollCaptureHintWindow?
    var autoScroller: AutoScroller?
    var manualScrollCaptureTimer: DispatchSourceTimer?
    /// Key monitor while capcap is deactivated for scroll capture, so any key
    /// stops scrolling and moves on to crop mode.
    var scrollCaptureKeyMonitor: Any?

    // Crop mode state — shown between scroll capture and the editor so the
    // user can trim any content auto-scroll over-shot.
    var isCropping = false
    var scrollCropView: ScrollCropView?
    var scrollCropControlWindow: ScrollCropControlWindow?

    var blocksHistoryNavigation: Bool {
        isWaitingForWindowCaptureOutput || isScrollCaptureBusy || isCropping
    }

    var isScrollCaptureBusy: Bool {
        isScrollCapturing || isScrollCaptureFinalizing
    }

    var shouldShowSelectionChrome: Bool {
        Self.shouldShowSelectionChrome(
            hasPreviewImage: canvasView?.hasPreviewImage == true,
            isScrollCaptureBusy: isScrollCaptureBusy,
            isCropping: isCropping
        )
    }

    static func shouldShowSelectionChrome(
        hasPreviewImage: Bool,
        isScrollCaptureBusy: Bool,
        isCropping: Bool
    ) -> Bool {
        !hasPreviewImage && !isScrollCaptureBusy && !isCropping
    }

    var isLiveScreenCaptureSession: Bool {
        overrideBaseImage == nil && onRecordingSelection != nil
    }

    var isScrollCaptureAllowed: Bool {
        isLiveScreenCaptureSession && !isWindowCapture
    }

    struct RestorableState {
        let canvasState: EditCanvasView.RestorableState
        let beautifyState: BeautifyState
        let overrideBaseImageCropRect: NSRect?
        let overrideBaseImage: NSImage?
        let selectionRect: NSRect
        let selectionViewRect: NSRect
        let captureRect: CGRect
        let selectionAdjustmentBounds: NSRect?
        var windowCapturePreparation: WindowCapturePreparation?
    }

    struct BeautifyState {
        let isActive: Bool
        let presetID: String?
        let shadowSize: CGFloat
    }

    // Drawing properties
    var currentColor: NSColor = EditorStyleDefaults.primaryColor
    var currentLineWidth: CGFloat = EditorStyleDefaults.standardLineWidth
    var currentNumberSize: CGFloat = EditorStyleDefaults.numberSize
    var currentArrowStyle: ArrowStyle = SCDefaults.lastArrowStyle
    var currentMosaicBlockSize: CGFloat = CGFloat(SCDefaults.mosaicBlockSize)
    var currentMosaicStyle: MosaicStyle = SCDefaults.mosaicStyle
    var currentMosaicBlurRadius: CGFloat = CGFloat(SCDefaults.mosaicBlurRadius)
    var currentFontSize: CGFloat = CGFloat(SCDefaults.lastTextFontSize)
    /// Font family for new text annotations. nil = the system bold default.
    var currentFontName: String? = SCDefaults.textFontName
    /// Whether new text annotations get a contrast outline.
    var currentTextStroke: Bool = SCDefaults.lastTextStroke
    /// Whether new text annotations render as callout bubbles with an arrow handle.
    var currentTextCallout: Bool = SCDefaults.lastTextCallout
    /// Whether new rectangle/ellipse annotations are filled.
    var currentShapeFillMode: ShapeFillMode = SCDefaults.lastShapeFillMode
    var currentShapeStrokeStyle: ShapeStrokeStyle = SCDefaults.lastShapeStrokeStyle
    /// Marker keeps its own color/size slot so toggling between pen and
    /// marker preserves each tool's last-used choice.
    var currentMarkerColor: NSColor = EditorStyleDefaults.markerColor
    var currentMarkerLineWidth: CGFloat = EditorStyleDefaults.markerLineWidth
    var currentEmoji: String?
    var recentEmojis: [String] = SCDefaults.recentEmojis
    var emojiPopover: NSPopover?
    var beautifyPresetPopover: NSPopover?
    var beautifyToolbarPresetIDs: [String] = SCDefaults.beautifyToolbarPresetIDs
    /// Last color sampled from the toolbar eyedropper. Persisted locally and
    /// shown as an ink-bottle control for color-capable annotation tools.
    var pickedColorSwatch: NSColor?

    var isTextEditing: Bool {
        canvasView?.isTextEditing == true
    }

    init(
        captureRect: CGRect,
        screen: NSScreen,
        selectionRect: NSRect,
        selectionViewRect: NSRect,
        hostSelectionView: SelectionView,
        preSnapshot: CGImage? = nil,
        overrideBaseImage: NSImage? = nil,
        windowBaseImage: NSImage? = nil,
        isWindowCapture: Bool = false,
        onRecordingSelection: ((NSRect, NSScreen) -> Void)? = nil,
        onRequestFocusReturn: (() -> Void)? = nil,
        keepsHostWindowAcrossSpaces: Bool = false,
        onComplete: @escaping (NSImage?) -> Void
    ) {
        self.captureRect = captureRect
        self.screen = screen
        self.selectionRect = selectionRect
        self.selectionViewRect = selectionViewRect
        self.hostSelectionView = hostSelectionView
        self.preSnapshot = preSnapshot
        self.overrideBaseImage = overrideBaseImage
        if let overrideBaseImage {
            let imageBounds = NSRect(origin: .zero, size: overrideBaseImage.size)
            self.overrideBaseImageCropRect = imageBounds
            self.croppedOverrideBaseImage = overrideBaseImage
        } else {
            self.overrideBaseImageCropRect = nil
            self.croppedOverrideBaseImage = nil
        }
        self.windowBaseImage = windowBaseImage
        self.keepsHostWindowAcrossSpaces = keepsHostWindowAcrossSpaces
        self.isWindowCapture = isWindowCapture
        self.onRecordingSelection = onRecordingSelection
        self.onRequestFocusReturn = onRequestFocusReturn
        self.onComplete = onComplete
        self.pickedColorSwatch = Self.color(fromHex: SCDefaults.lastPickedColorHex)
    }

    func attachWindowCapturePreparation(_ preparation: WindowCapturePreparation?) {
        detachWindowCapturePreparation()
        guard let preparation else { return }
        windowCapturePreparation = preparation
        windowCaptureObserver = preparation.observe { [weak self, weak preparation] image in
            guard let self, let preparation,
                  self.windowCapturePreparation === preparation else { return }
            self.applyPreparedWindowImage(image)
        }
    }

    func detachWindowCapturePreparation() {
        if let windowCaptureObserver {
            windowCapturePreparation?.removeObserver(windowCaptureObserver)
        }
        windowCaptureObserver = nil
        windowCapturePreparation = nil
    }

    func applyPreparedWindowImage(_ image: NSImage) {
        guard let canvasView else { return }
        // Rotation turns the frozen capture into a fixed-image document. Keep
        // its source coordinates and crop, replacing only that source's alpha.
        if overrideBaseImage != nil {
            overrideBaseImage = image
            croppedOverrideBaseImage = overrideBaseImageCropRect.flatMap {
                FixedImageCropRenderer.crop(image, to: $0)
            } ?? image
            canvasView.overrideBaseImage = effectiveOverrideBaseImage
        }
        if isWindowCapture {
            windowBaseImage = image
            canvasView.windowBaseImage = image
        }
        if isBeautifyActive, canvasView.previewImage == nil {
            canvasView.externalBaseImage = effectiveOverrideBaseImage ?? image
        }
        canvasView.needsDisplay = true
        // No show(), restoreState(), focus change, or undo mutation here: an
        // annotation gesture may be in progress while the worker completes.
        if let alert = windowCaptureWaitAlert {
            alert.window.sheetParent?.endSheet(alert.window, returnCode: .OK)
        }
    }

    func show() {
        guard let hostSelectionView else {
            onComplete(nil)
            requestFocusReturn()
            return
        }

        let canvasSize = canvasContentSize(for: selectionViewRect.size)
        let scrollView = EditorScrollView(frame: selectionViewRect)
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = canvasSize.height > selectionViewRect.height + 0.5
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.automaticallyAdjustsContentInsets = false

        let canvas = EditCanvasView(frame: NSRect(origin: .zero, size: canvasSize))
        canvas.setAccessibilityIdentifier("screenshot-editor-canvas")
        canvas.setAccessibilityElement(true)
        canvas.setAccessibilityRole(.image)
        canvas.setAccessibilityLabel("截图标注画布")
        canvas.setAccessibilityValue("0")
        canvas.hostSelectionView = hostSelectionView
        canvas.captureRect = captureRect
        canvas.captureScreen = screen
        canvas.preSnapshot = preSnapshot
        canvas.overrideBaseImage = effectiveOverrideBaseImage
        canvas.windowBaseImage = windowBaseImage
        canvas.autoresizingMask = []
        canvas.onAnnotationSelected = { [weak self] annotation in
            self?.handleAnnotationSelectionChanged(annotation)
        }
        canvas.onMultiSelectionChanged = { [weak self] isMultiSelecting in
            if isMultiSelecting {
                self?.selectTool(.none)
            }
        }
        canvas.onHistoryStateChanged = { [weak self] canUndo, canRedo in
            self?.updateHistoryButtons(canUndo: canUndo, canRedo: canRedo)
        }
        canvas.onImageRotationChanged = { [weak self] in
            self?.layoutRotatedImage()
        }
        canvas.onEmojiStamped = { [weak self] in
            self?.handleEmojiStamped()
        }

        let container = BeautifyContainerView(canvasView: canvas)
        container.autoresizingMask = []

        scrollView.documentView = container
        scrollView.editorCanvasView = canvas
        scrollView.isInteractionEnabled = overrideBaseImage != nil

        self.canvasScrollView = scrollView
        self.canvasView = canvas
        self.beautifyContainerView = container
        hostSelectionView.addSubview(scrollView)
        resetCanvasScrollPosition()

        // Sits above `scrollView` so the dashed border + handles stay
        // visible when beautify expands the canvas frame with a gradient
        // background. Only handle hits are claimed; everything else falls
        // through to the canvas / SelectionView underneath.
        let overlay = SelectionChromeOverlay(frame: hostSelectionView.bounds)
        overlay.autoresizingMask = [.width, .height]
        overlay.selectionView = hostSelectionView
        hostSelectionView.addSubview(overlay)
        self.selectionChromeOverlay = overlay

        showToolbar()
        // The first editor frame includes the interactive canvas, border,
        // handles and toolbar, even while its precise silhouette is pending.
        repositionFloatingChrome()
        updateEditorInteractionState()
        updateHistoryButtons(canUndo: canvas.canUndo, canRedo: canvas.canRedo)
        if SCDefaults.lastBeautifyEnabled {
            activateBeautify()
        }
        bringEditorToFront()
    }

    func showToolbar(layout: ToolbarLayout = SCDefaults.toolbarLayout) {
        guard let hostSelectionView else { return }
        let availableWidth = hostSelectionView.bounds.width - 2 * EditorToolbarPlacement.edgeMargin
        if !layout.more.isEmpty {
            let grid = EditorToolbarView(items: layout.more, orientation: .grid, availableWidth: availableWidth)
            wireToolbarCallbacks(grid)
            styleFloatingHUD(grid)
            moreToolbarView = grid
        }

        // Each toolbar exists only when the user has assigned tools to it.
        if !layout.primary.isEmpty || moreToolbarView != nil {
            let tv = EditorToolbarView(items: layout.primary, orientation: .horizontal,
                                       showsMore: moreToolbarView != nil, availableWidth: availableWidth)
            tv.onMore = { [weak self] in self?.toggleMore() }
            wireToolbarCallbacks(tv)
            tv.frame = toolbarRect(in: hostSelectionView.bounds, size: tv.preferredSize)
            styleFloatingHUD(tv)
            self.toolbarView = tv
            hostSelectionView.addSubview(tv)
        }

        if !layout.side.isEmpty {
            let sv = EditorToolbarView(items: layout.side, orientation: .vertical, availableWidth: availableWidth)
            wireToolbarCallbacks(sv)
            sv.frame = sideToolbarRect(
                in: hostSelectionView.bounds,
                size: sv.preferredSize,
                avoiding: toolbarView?.frame
            )
            styleFloatingHUD(sv)
            self.sideToolbarView = sv
            hostSelectionView.addSubview(sv)
        }

        updateCaptureActionAvailability()
    }

    /// Injects the controller's action callbacks into a toolbar. Both the
    /// primary and the side toolbar share the same wiring — a tool behaves
    /// identically regardless of which bar it was dragged to.
    func wireToolbarCallbacks(_ tv: EditorToolbarView) {
        tv.onItemTriggered = { [weak self] item in
            _ = self?.performToolbarItem(item, togglesSelectedTool: true)
        }
        tv.onMoveSelectionStart = { [weak self] in self?.handleMoveSelectionStart() }
        tv.onMoveSelectionDrag = { [weak self] delta in self?.handleMoveSelectionDrag(delta: delta) }
        tv.onMoveSelectionEnd = { [weak self] in self?.handleMoveSelectionEnd() }
    }

    @discardableResult
// swiftlint:disable:next cyclomatic_complexity
    func performToolbarItem(
        _ item: ToolbarItemID,
        togglesSelectedTool: Bool
    ) -> Bool {
        if isWaitingForWindowCaptureOutput {
            if item == .close { close() }
            return true
        }
        dismissMore()
        if let tool = item.editTool {
            selectTool(togglesSelectedTool && activeTool == tool ? .none : tool)
            return true
        }

        switch item {
        case .insertImage:
            showInsertImageMenu()
        case .colorPicker:
            runColorPicker()
        case .undo:
            _ = canvasView?.undo()
        case .redo:
            _ = canvasView?.redo()
        case .scrollCapture:
            toggleScrollCapture()
        case .beautify:
            toggleBeautify()
        case .rotate:
            showRotationSubToolbar()
        case .qrCode:
            performQRCodeRecognition()
        case .ocr:
            performOCR()
        case .screenshotTranslate:
            performScreenshotTranslation()
        case .save:
            save()
        case .upload:
            guard SCDefaults.hasUsableUploadProvider else { return false }
            upload()
        case .pin:
            pin()
        case .record:
            guard onRecordingSelection != nil else { return false }
            record()
        case .close:
            close()
        case .confirm:
            confirm()
        case .moveSelection:
            return false
        case .rectangle, .ellipse, .arrow, .line, .pen, .marker, .spotlight,
             .mosaic, .eraser, .magnifier, .numbered, .text, .emoji:
            return false
        }
        return true
    }

    /// Output is one explicit transaction. A sheet freezes input only after an
    /// output request, so its annotations cannot change while alpha is pending.
    /// Subsequent hotkeys cannot overwrite the original intent; Cancel resumes
    /// editing without canceling the document's background preparation.
    func deferUntilWindowCaptureReady(_ item: ToolbarItemID) -> Bool {
        guard isPreparingWindowCapture else { return false }
        guard pendingWindowCaptureAction == nil else { return true }
        guard let hostWindow = hostSelectionView?.window else { return true }
        canvasView?.commitActiveTextEditing()
        dismissEmojiPopover()
        dismissBeautifyPresetPopover()
        pendingWindowCaptureAction = item
        let alert = NSAlert()
        alert.messageText = L10n.windowCapturePreparing
        alert.addButton(withTitle: L10n.tipCancel)
        let spinner = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
        spinner.style = .spinning
        spinner.startAnimation(nil)
        alert.accessoryView = spinner
        windowCaptureWaitAlert = alert
        alert.beginSheetModal(for: hostWindow) { [weak self, weak alert] response in
            guard let self, let alert, self.windowCaptureWaitAlert === alert else { return }
            let action = self.pendingWindowCaptureAction
            self.pendingWindowCaptureAction = nil
            self.windowCaptureWaitAlert = nil
            if response == .OK, let action {
                _ = self.performToolbarItem(action, togglesSelectedTool: false)
            } else {
                self.bringEditorToFront()
            }
        }
        return true
    }

    @discardableResult
    func cancelWindowCaptureOutput() -> Bool {
        guard let alert = windowCaptureWaitAlert else { return false }
        pendingWindowCaptureAction = nil
        alert.window.sheetParent?.endSheet(alert.window, returnCode: .cancel)
        return true
    }

    func handleWindowCaptureWaitKeyDown(_ event: NSEvent) -> Bool {
        guard isWaitingForWindowCaptureOutput else { return false }
        if event.keyCode == 53 { cancelWindowCaptureOutput() }
        return true
    }

    /// Includes the detached grid for state updates.
    var toolbars: [EditorToolbarView] {
        [toolbarView, sideToolbarView, moreToolbarView].compactMap { $0 }
    }

    func updateHistoryButtons(canUndo: Bool, canRedo: Bool) {
        toolbars.forEach {
            $0.setUndoEnabled(canUndo)
            $0.setRedoEnabled(canRedo)
        }
    }

    func updateCaptureActionAvailability() {
        let scrollCaptureEnabled = isScrollCaptureAllowed && !isScrollCaptureBusy && canvasView?.hasPreviewImage != true
        let recordingEnabled = isLiveScreenCaptureSession && !isScrollCaptureBusy
        toolbars.forEach {
            $0.setScrollCaptureEnabled(scrollCaptureEnabled)
            $0.setRecordingEnabled(recordingEnabled)
        }
    }

    /// Frame the option sub-toolbars (color/size, text, beautify) anchor
    /// against — the primary toolbar when it exists, otherwise the side
    /// toolbar, so options still appear if the user emptied the primary bar.
    var subToolbarAnchorFrame: NSRect? {
        toolbarView?.frame ?? sideToolbarView?.frame
    }

    func updateLayout(selectionRect: NSRect, selectionViewRect: NSRect, captureRect: CGRect) {
        dismissQRCodeOverlay()
        if !isWindowCapture, overrideBaseImage == nil {
            detachWindowCapturePreparation()
            windowBaseImage = nil
        }
        let previousSelectionViewRect = self.selectionViewRect
        self.selectionRect = selectionRect
        self.selectionViewRect = selectionViewRect
        self.captureRect = captureRect

        if let overrideBaseImage,
           let currentCropRect = overrideBaseImageCropRect {
            let rotation = canvasView?.imageRotation ?? .none
            let transform = rotation.transform(for: overrideBaseImage.size)
            let imageBounds = NSRect(origin: .zero, size: rotation.orientedSize(overrideBaseImage.size))
            let orientedCropRect = FixedImageCropGeometry.adjustedSourceRect(
                currentCropRect.applying(transform),
                from: previousSelectionViewRect,
                to: selectionViewRect,
                imageBounds: imageBounds
            )
            let adjustedCropRect = orientedCropRect.applying(transform.inverted())
            canvasView?.preserveAnnotationImagePositions(from: currentCropRect, to: adjustedCropRect)
            overrideBaseImageCropRect = adjustedCropRect
            croppedOverrideBaseImage = FixedImageCropRenderer.crop(
                overrideBaseImage,
                to: adjustedCropRect
            ) ?? croppedOverrideBaseImage
            canvasView?.overrideBaseImage = effectiveOverrideBaseImage
            hostSelectionView?.selectionSizeLabelOverride = Self.cropSizeLabelText(
                rotation.orientedSize(adjustedCropRect.size)
            )
        }

        if !isWindowCapture {
            canvasView?.windowBaseImage = nil
        }

        let canvasSize = canvasContentSize(for: selectionViewRect.size)
        if overrideBaseImage == nil {
            canvasView?.preserveAnnotationScreenPositions(
                from: previousSelectionViewRect,
                to: selectionViewRect
            )
        }
        canvasView?.updateViewportSize(canvasSize)
        beautifyContainerView?.canvasSizeDidChange()
        canvasView?.captureRect = captureRect
        canvasView?.captureScreen = screen

        if isBeautifyActive {
            canvasView?.beautifyCornerRadius = isWindowCapture ? nil : BeautifyRenderer.innerCornerRadius
        }

        // Beautify caches the cropped screenshot in `externalBaseImage` so the
        // canvas can clip it to rounded corners. Without re-cropping here, a
        // selection resize would just stretch the cached image to the new
        // canvas frame instead of revealing a different region of the screen.
        if isBeautifyActive,
           let canvasView,
           canvasView.previewImage == nil {
            canvasView.externalBaseImage = windowShapedBaseImage(
                from: canvasView.resolveBaseImageForEditing()
            )
        }

        canvasView?.needsDisplay = true

        // Resize the scroll view (and beautified outer when active) before
        // positioning floating chrome so toolbar anchors against the right rect.
        updateCanvasFrameForBeautify()

        updateCaptureActionAvailability()
        repositionFloatingChrome()
    }

    func canvasContentSize(for viewportSize: NSSize) -> NSSize {
        guard
            let image = effectiveOverrideBaseImage,
            image.size.width > 0,
            image.size.height > 0,
            viewportSize.width > 0
        else {
            return viewportSize
        }

        let rotation = canvasView?.imageRotation ?? .none
        let presentationScale = canvasView?.presentationScale ?? 1
        let scale = viewportSize.width / rotation.orientedSize(image.size).width / presentationScale
        return NSSize(
            width: image.size.width * scale,
            height: max(1, floor(image.size.height * scale))
        )
    }

    var effectiveOverrideBaseImage: NSImage? {
        croppedOverrideBaseImage ?? overrideBaseImage
    }

    static func cropSizeLabelText(_ size: NSSize) -> String {
        "\(max(1, Int(round(size.width)))) x \(max(1, Int(round(size.height))))"
    }

    func selectTool(_ tool: EditTool) {
        // Beautify stays active — tools and beautify coexist so the user
        // can draw on top of the beautified live preview.
        dismissQRCodeOverlay()

        if tool != .none {
            canvasView?.clearMultiSelection()
        }
        activeTool = tool
        canvasView?.activeTool = tool
        normalizeShapeStrokeStyle(for: tool)
        pushCurrentStyleToCanvas()
        toolbars.forEach { $0.updateSelection(tool: tool) }
        updateEditorInteractionState()

        showSubToolbar(for: tool)

        // Restore focus to the overlay window after toolbar interaction so
        // keyboard input no longer falls through to the captured app.
        bringEditorToFront()
    }

    /// Selection in the canvas changed. When an annotation gets selected we
    /// switch to its matching tool and rebuild the sub-toolbar with the
    /// annotation's own values, so the user can adjust color / size /
    /// font-size of the selected mark without entering edit mode.
    func handleAnnotationSelectionChanged(_ annotation: Annotation?) {
        guard let annotation else { return }
        guard let tool = tool(for: annotation), tool != .none else { return }

        seedCurrentValues(from: annotation)
        pushCurrentStyleToCanvas()

        if activeTool != tool {
            // selectTool rebuilds the sub-toolbar; the seeded values flow in.
            selectTool(tool)
        } else {
            // Same tool — rebuild the sub-toolbar to refresh displayed values.
            showSubToolbar(for: tool)
        }
    }

    func pushCurrentStyleToCanvas() {
        canvasView?.currentColor = currentColor
        canvasView?.currentLineWidth = currentLineWidth
        canvasView?.currentNumberSize = currentNumberSize
        canvasView?.currentArrowStyle = currentArrowStyle
        canvasView?.currentMosaicBlockSize = currentMosaicBlockSize
        canvasView?.currentMosaicStyle = currentMosaicStyle
        canvasView?.currentMosaicBlurRadius = currentMosaicBlurRadius
        canvasView?.currentFontSize = currentFontSize
        canvasView?.currentFontName = currentFontName
        canvasView?.currentTextStroke = currentTextStroke
        canvasView?.currentTextCallout = currentTextCallout
        canvasView?.currentShapeFillMode = currentShapeFillMode
        canvasView?.currentShapeStrokeStyle = currentShapeStrokeStyle
        canvasView?.currentEmoji = currentEmoji
        canvasView?.currentMarkerColor = currentMarkerColor
        canvasView?.currentMarkerLineWidth = currentMarkerLineWidth
    }

    func tool(for annotation: Annotation) -> EditTool? {
        switch annotation {
        case is TextAnnotation: return .text
        case is RectAnnotation: return .rectangle
        case is EllipseAnnotation: return .ellipse
        case is ArrowAnnotation: return .arrow
        case is LineAnnotation: return .line
        case is PenAnnotation: return .pen
        case is MarkerAnnotation: return .marker
        case is SpotlightAnnotation: return .spotlight
        case is MosaicAnnotation: return .mosaic
        case is MagnifierAnnotation: return .magnifier
        case is NumberAnnotation: return .numbered
        case is EmojiAnnotation: return .emoji
        default: return nil
        }
    }

    /// Pull color / size / font-size off the annotation into the matching
    /// "current" slot so the next sub-toolbar rebuild reflects them and
    /// any new annotation created afterward inherits the same look.
    func seedCurrentValues(from annotation: Annotation) {
        switch annotation {
        case let t as TextAnnotation:
            currentColor = t.color
            currentFontSize = t.fontSize
            currentFontName = t.fontName
            currentTextStroke = t.hasStroke
            currentTextCallout = t.hasCallout
        case let p as PenAnnotation:
            currentColor = p.color
            currentLineWidth = p.lineWidth
        case let m as MarkerAnnotation:
            currentMarkerColor = m.color
            currentMarkerLineWidth = m.lineWidth
        case let mosaic as MosaicAnnotation:
            currentMosaicBlockSize = mosaic.blockSize
            currentMosaicStyle = mosaic.style
            currentMosaicBlurRadius = mosaic.blurRadius
        case let magnifier as MagnifierAnnotation:
            currentColor = magnifier.color
            currentLineWidth = magnifier.lineWidth
        case let r as RectAnnotation:
            currentColor = r.color
            currentLineWidth = r.lineWidth
            currentShapeFillMode = r.fillMode
            currentShapeStrokeStyle = r.strokeStyle
        case let e as EllipseAnnotation:
            currentColor = e.color
            currentLineWidth = e.lineWidth
            currentShapeFillMode = e.fillMode
            currentShapeStrokeStyle = e.strokeStyle == .rounded ? .standard : e.strokeStyle
        case let a as ArrowAnnotation:
            currentColor = a.color
            currentLineWidth = a.lineWidth
            currentArrowStyle = a.style
            canvasView?.currentColor = a.color
            canvasView?.currentLineWidth = a.lineWidth
            canvasView?.currentArrowStyle = a.style
        case let l as LineAnnotation:
            currentColor = l.color
            currentLineWidth = l.lineWidth
        case let n as NumberAnnotation:
            currentColor = n.color
            currentNumberSize = n.size
        case is EmojiAnnotation:
            currentEmoji = nil
            canvasView?.currentEmoji = nil
        default:
            break
        }
    }

    func normalizeShapeStrokeStyle(for tool: EditTool) {
        guard tool == .ellipse, currentShapeStrokeStyle == .rounded else { return }
        currentShapeStrokeStyle = .standard
    }

    func showSubToolbar(for tool: EditTool) {
        defer { repositionFloatingChrome() }
        dismissEmojiPopover()
        dismissBeautifyPresetPopover()
        subToolbarView?.removeFromSuperview()
        subToolbarView = nil
        toolbars.forEach { $0.setActive(false, for: .rotate) }

        switch tool {
        case .pen, .line:
            showColorSizeSubToolbar(
                sizes: EditorStyleDefaults.standardLineSizes,
                dynamicColor: pickedColorSwatch,
                currentSize: currentLineWidth,
                onSize: { [weak self] size in
                    self?.setCurrentDrawingLineWidth(size)
                }
            )
        case .arrow:
            showColorSizeSubToolbar(
                sizes: EditorStyleDefaults.standardLineSizes,
                dynamicColor: pickedColorSwatch,
                currentSize: currentLineWidth,
                width: ColorSizeSubToolbar.preferredWidth(
                    sizes: EditorStyleDefaults.standardLineSizes,
                    dynamicColor: pickedColorSwatch,
                    showsShapeFillModes: false,
                    showsArrowStyles: true
                ),
                onSize: { [weak self] size in
                    self?.setCurrentDrawingLineWidth(size)
                },
                arrowStyle: currentArrowStyle,
                onArrowStyle: { [weak self] style in
                    self?.setArrowStyle(style)
                }
            )
        case .rectangle, .ellipse:
            showColorSizeSubToolbar(
                sizes: EditorStyleDefaults.standardLineSizes,
                dynamicColor: pickedColorSwatch,
                currentSize: currentLineWidth,
                width: ColorSizeSubToolbar.preferredWidth(
                    sizes: EditorStyleDefaults.standardLineSizes,
                    dynamicColor: pickedColorSwatch,
                    showsShapeFillModes: true,
                    showsShapeStrokeStyles: true,
                    shapeStrokePreviewShape: tool == .ellipse ? .ellipse : .rectangle
                ),
                onSize: { [weak self] size in
                    self?.setCurrentDrawingLineWidth(size)
                },
                shapeFillMode: currentShapeFillMode,
                onShapeFillMode: { [weak self] mode in
                    self?.setShapeFillMode(mode)
                },
                shapeStrokeStyle: currentShapeStrokeStyle,
                shapeStrokePreviewShape: tool == .ellipse ? .ellipse : .rectangle,
                onShapeStrokeStyle: { [weak self] style in
                    self?.setShapeStrokeStyle(style)
                }
            )
        case .magnifier:
            showColorSizeSubToolbar(
                sizes: EditorStyleDefaults.standardLineSizes,
                dynamicColor: pickedColorSwatch,
                currentSize: currentLineWidth,
                onSize: { [weak self] size in
                    self?.setCurrentDrawingLineWidth(size)
                }
            )
        case .marker:
            showColorSizeSubToolbar(
                sizes: EditorStyleDefaults.markerLineSizes,
                currentColor: currentMarkerColor,
                dynamicColor: pickedColorSwatch,
                currentSize: currentMarkerLineWidth,
                sizeMaxValue: CGFloat(SCDefaults.markerLineWidthMax),
                onColor: { [weak self] color in
                    self?.setCurrentMarkerColor(color)
                },
                onSize: { [weak self] size in
                    self?.setCurrentMarkerLineWidth(size)
                }
            )
        case .text:
            showTextSubToolbar()
        case .emoji:
            showEmojiSubToolbar()
        case .numbered:
            showColorSizeSubToolbar(
                sizes: [CGFloat(SCDefaults.numberSizeDefault)],
                dynamicColor: pickedColorSwatch,
                currentSize: currentNumberSize,
                sizeMinValue: CGFloat(SCDefaults.numberSizeMin),
                sizeMaxValue: CGFloat(SCDefaults.numberSizeMax),
                onSize: { [weak self] size in
                    self?.setCurrentNumberSize(size)
                }
            )
        case .mosaic:
            showMosaicSubToolbar()
        case .eraser:
            // The eraser has no sub-toolbar — drag over annotations to delete.
            break
        default:
            break
        }
    }

    func showColorSizeSubToolbar(
        sizes: [CGFloat],
        currentColor: NSColor? = nil,
        dynamicColor: NSColor? = nil,
        currentSize: CGFloat,
        width: CGFloat? = nil,
        sizeMinValue: CGFloat = CGFloat(SCDefaults.editorLineWidthMin),
        sizeMaxValue: CGFloat = CGFloat(SCDefaults.editorLineWidthMax),
        onColor: ((NSColor) -> Void)? = nil,
        onSize: ((CGFloat) -> Void)? = nil,
        shapeFillMode: ShapeFillMode? = nil,
        onShapeFillMode: ((ShapeFillMode) -> Void)? = nil,
        shapeStrokeStyle: ShapeStrokeStyle? = nil,
        shapeStrokePreviewShape: ShapeStrokePreviewShape = .rectangle,
        onShapeStrokeStyle: ((ShapeStrokeStyle) -> Void)? = nil,
        arrowStyle: ArrowStyle? = nil,
        onArrowStyle: ((ArrowStyle) -> Void)? = nil
    ) {
        guard let hostSelectionView, let toolbarFrame = subToolbarAnchorFrame else { return }
        let offset: CGFloat = isBeautifyActive ? (36 + 4) : 0
        let resolvedWidth = width ?? ColorSizeSubToolbar.preferredWidth(
            sizes: sizes,
            dynamicColor: dynamicColor,
            showsShapeFillModes: shapeFillMode != nil,
            showsArrowStyles: arrowStyle != nil,
            showsShapeStrokeStyles: shapeStrokeStyle != nil,
            shapeStrokePreviewShape: shapeStrokePreviewShape
        )
        let subRect = subToolbarRect(
            width: resolvedWidth,
            height: 36,
            toolbarFrame: toolbarFrame,
            in: hostSelectionView.bounds,
            offset: offset
        )

        let resolvedColor = currentColor ?? self.currentColor
        let view = ColorSizeSubToolbar(
            frame: subRect,
            sizes: sizes,
            currentColor: resolvedColor,
            dynamicColor: dynamicColor,
            currentSize: currentSize,
            sizeMinValue: sizeMinValue,
            sizeMaxValue: sizeMaxValue,
            shapeFillMode: shapeFillMode,
            shapeStrokeStyle: shapeStrokeStyle,
            shapeStrokePreviewShape: shapeStrokePreviewShape,
            arrowStyle: arrowStyle
        )
        view.onColorChanged = { [weak self] color in
            if let onColor {
                onColor(color)
            } else {
                self?.setCurrentDrawingColor(color)
            }
            // Push the same color onto whatever annotation is currently
            // selected. With no selection this is a no-op, so the call is
            // safe to make from every tool's color path.
            self?.canvasView?.mutateSelectedAnnotationAtomic { $0.withColor(color) }
        }
        view.onSizeBegan = { [weak self] in
            self?.canvasView?.beginSelectionAdjustment()
        }
        view.onSizeChanged = { [weak self] size in
            onSize?(size)
            self?.canvasView?.mutateSelectedAnnotationLive { $0.withLineWidth(size) }
        }
        view.onSizeEnded = { [weak self] in
            self?.canvasView?.commitSelectionAdjustment()
        }
        view.onShapeFillModeChanged = onShapeFillMode
        view.onShapeStrokeStyleChanged = onShapeStrokeStyle
        view.onArrowStyleChanged = onArrowStyle
        styleFloatingHUD(view)
        hostSelectionView.addSubview(view)
        subToolbarView = view
    }

    func showTextSubToolbar() {
        guard let hostSelectionView, let toolbarFrame = subToolbarAnchorFrame else { return }
        let offset: CGFloat = isBeautifyActive ? (36 + 4) : 0
        let subRect = subToolbarRect(
            width: TextSubToolbar.preferredWidth(dynamicColor: pickedColorSwatch),
            height: 36,
            toolbarFrame: toolbarFrame,
            in: hostSelectionView.bounds,
            offset: offset
        )

        let view = TextSubToolbar(
            frame: subRect,
            currentColor: currentColor,
            currentFontSize: currentFontSize,
            currentFontName: currentFontName,
            dynamicColor: pickedColorSwatch,
            strokeEnabled: currentTextStroke,
            calloutEnabled: currentTextCallout
        )
        view.onColorChanged = { [weak self] color in
            self?.setCurrentDrawingColor(color)
            self?.canvasView?.mutateSelectedAnnotationAtomic { $0.withColor(color) }
        }
        view.onStrokeChanged = { [weak self] enabled in
            self?.currentTextStroke = enabled
            self?.canvasView?.currentTextStroke = enabled
            SCDefaults.lastTextStroke = enabled
            // Apply to the selected text annotation, if any. Other annotation
            // types carry no outline, so the transform leaves them untouched.
            self?.canvasView?.mutateSelectedAnnotationAtomic { annotation in
                (annotation as? TextAnnotation)?.withStroke(enabled) ?? annotation
            }
        }
        view.onCalloutChanged = { [weak self] enabled in
            self?.currentTextCallout = enabled
            self?.canvasView?.currentTextCallout = enabled
            SCDefaults.lastTextCallout = enabled
            self?.canvasView?.mutateSelectedAnnotationAtomic { annotation in
                (annotation as? TextAnnotation)?.withCallout(enabled) ?? annotation
            }
        }
        view.onFontSizeBegan = { [weak self] in
            self?.canvasView?.beginSelectionAdjustment()
        }
        view.onFontSizeChanged = { [weak self] size in
            self?.currentFontSize = size
            self?.canvasView?.currentFontSize = size
            SCDefaults.lastTextFontSize = Double(size)
            self?.canvasView?.mutateSelectedAnnotationLive { $0.withFontSize(size) }
        }
        view.onFontSizeEnded = { [weak self] in
            self?.canvasView?.commitSelectionAdjustment()
        }
        view.onFontNameChanged = { [weak self] fontName in
            self?.currentFontName = fontName
            self?.canvasView?.currentFontName = fontName
            SCDefaults.textFontName = fontName
            self?.canvasView?.mutateSelectedAnnotationAtomic { annotation in
                (annotation as? TextAnnotation)?.withFontName(fontName) ?? annotation
            }
        }
        view.onFontMenuClosed = { [weak self] in
            self?.bringEditorToFront()
        }
        styleFloatingHUD(view)
        hostSelectionView.addSubview(view)
        subToolbarView = view
    }

    func showMosaicSubToolbar() {
        guard let hostSelectionView, let toolbarFrame = subToolbarAnchorFrame else { return }
        let offset: CGFloat = isBeautifyActive ? (36 + 4) : 0
        let subRect = subToolbarRect(
            width: MosaicSubToolbar.preferredWidth,
            height: 36,
            toolbarFrame: toolbarFrame,
            in: hostSelectionView.bounds,
            offset: offset
        )

        let view = MosaicSubToolbar(
            frame: subRect,
            style: currentMosaicStyle,
            blockSize: currentMosaicBlockSize,
            blurRadius: currentMosaicBlurRadius
        )
        view.onAdjustmentBegan = { [weak self] in
            self?.canvasView?.beginSelectionAdjustment()
        }
        view.onSettingsChanged = { [weak self] style, blockSize, blurRadius in
            guard let self else { return }
            self.currentMosaicStyle = style
            self.currentMosaicBlockSize = blockSize
            self.currentMosaicBlurRadius = blurRadius
            self.canvasView?.currentMosaicStyle = style
            self.canvasView?.currentMosaicBlockSize = blockSize
            self.canvasView?.currentMosaicBlurRadius = blurRadius
            SCDefaults.mosaicStyle = style
            SCDefaults.mosaicBlockSize = Double(blockSize)
            SCDefaults.mosaicBlurRadius = Double(blurRadius)
            self.canvasView?.mutateSelectedMosaicLive(
                style: style, blockSize: blockSize, blurRadius: blurRadius
            )
        }
        view.onAdjustmentEnded = { [weak self] in
            self?.canvasView?.commitSelectionAdjustment()
            self?.bringEditorToFront()
        }
        styleFloatingHUD(view)
        hostSelectionView.addSubview(view)
        subToolbarView = view
    }

    func showEmojiSubToolbar() {
        guard let hostSelectionView, let toolbarFrame = subToolbarAnchorFrame else { return }
        let offset: CGFloat = isBeautifyActive ? (36 + 4) : 0
        let width = min(
            EmojiSubToolbar.preferredVisibleWidth,
            max(EmojiSubToolbar.minimumVisibleWidth, hostSelectionView.bounds.width - 16)
        )
        let subRect = subToolbarRect(
            width: width,
            height: 42,
            toolbarFrame: toolbarFrame,
            in: hostSelectionView.bounds,
            offset: offset
        )

        let view = EmojiSubToolbar(
            frame: subRect,
            emojis: Self.recentEmojiChoices(from: recentEmojis),
            selectedEmoji: currentEmoji
        )
        view.onEmojiSelected = { [weak self, weak view] emoji in
            self?.selectEmoji(emoji, subToolbar: view, promotesToRecent: false)
        }
        view.onMoreRequested = { [weak self, weak view] anchor in
            self?.showEmojiPicker(anchoredTo: anchor, subToolbar: view)
        }
        styleFloatingHUD(view)
        hostSelectionView.addSubview(view)
        subToolbarView = view
    }

    func selectEmoji(_ emoji: String, subToolbar: EmojiSubToolbar?, promotesToRecent: Bool) {
        currentEmoji = emoji
        canvasView?.currentEmoji = emoji
        let visibleEmojis = Self.recentEmojiChoices(from: recentEmojis)
        if promotesToRecent, !visibleEmojis.contains(emoji) {
            promoteRecentEmoji(emoji)
            subToolbar?.emojis = Self.recentEmojiChoices(from: recentEmojis)
        }
        subToolbar?.selectedEmoji = emoji
        dismissEmojiPopover()
        bringEditorToFront()
    }

    func showEmojiPicker(anchoredTo anchor: NSView, subToolbar: EmojiSubToolbar?) {
        dismissBeautifyPresetPopover()
        dismissEmojiPopover()

        let picker = EmojiPickerView(
            frame: NSRect(origin: .zero, size: EmojiPickerView.preferredSize),
            emojis: Self.emojiPickerChoices,
            selectedEmoji: currentEmoji
        )
        picker.onEmojiSelected = { [weak self, weak subToolbar] emoji in
            self?.selectEmoji(emoji, subToolbar: subToolbar, promotesToRecent: true)
        }

        let viewController = NSViewController()
        viewController.view = picker

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = EmojiPickerView.preferredSize
        popover.contentViewController = viewController
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        emojiPopover = popover
    }

    func dismissEmojiPopover() {
        emojiPopover?.performClose(nil)
        emojiPopover = nil
    }

    func dismissBeautifyPresetPopover() {
        beautifyPresetPopover?.performClose(nil)
        beautifyPresetPopover = nil
    }

    func promoteRecentEmoji(_ emoji: String) {
        var next = [emoji]
        for existing in Self.recentEmojiChoices(from: recentEmojis) where existing != emoji {
            next.append(existing)
        }
        for fallback in Self.defaultRecentEmojiChoices where !next.contains(fallback) {
            next.append(fallback)
        }
        recentEmojis = Array(next.prefix(Self.recentEmojiLimit))
        SCDefaults.recentEmojis = recentEmojis
    }

    func handleEmojiStamped() {
        currentEmoji = nil
        canvasView?.currentEmoji = nil
        (subToolbarView as? EmojiSubToolbar)?.selectedEmoji = nil
        dismissEmojiPopover()
        NSCursor.arrow.set()
    }

    func updateSubToolbarPosition() {
        guard
            let hostSelectionView,
            let subToolbarView,
            let toolbarFrame = subToolbarAnchorFrame
        else { return }

        // When the beautify gradient picker is up, keep the tool's color/size
        // sub-toolbar shifted below it so the two rows don't overlap.
        let offset: CGFloat = isBeautifyActive ? (36 + 4) : 0
        subToolbarView.frame = subToolbarRect(
            width: subToolbarView.frame.width,
            height: subToolbarView.frame.height,
            toolbarFrame: toolbarFrame,
            in: hostSelectionView.bounds,
            offset: offset
        )
    }

    /// Reposition the main toolbar, beautify gradient row, tool color/size
    /// row, and selection chrome overlay against the current `selectionViewRect`
    /// and beautify state. Called whenever the underlying geometry changes —
    /// beautify toggles, preset/projection changes, or the user resizes the
    /// selection.
    func repositionFloatingChrome() {
        // Moving the slider while it tracks the pointer changes its local
        // mouse coordinates, feeding a new value back into the layout again.
        guard !isAdjustingBeautifyShadowSize else { return }
        guard let hostSelectionView else { return }
        if let toolbarView {
            if isMoreOpen, let grid = moreToolbarView {
                let bounds = hostSelectionView.bounds
                let rect = outerVisualRect(in: bounds)
                let room = max(rect.minY - bounds.minY, bounds.maxY - screen.safeAreaInsets.top - rect.maxY)
                grid.fitGrid(availableHeight: room - toolbarView.frame.height - 2 * EditorToolbarPlacement.edgeMargin - 4)
            }
            toolbarView.frame = toolbarRect(
                in: hostSelectionView.bounds,
                size: toolbarView.preferredSize
            )
        }
        if let sideToolbarView {
            sideToolbarView.frame = sideToolbarRect(
                in: hostSelectionView.bounds,
                size: sideToolbarView.preferredSize,
                avoiding: toolbarView?.frame
            )
        }
        if isMoreOpen, let grid = moreToolbarView, let main = toolbarView {
            grid.frame = subToolbarRect(width: grid.preferredSize.width, height: grid.preferredSize.height,
                                        toolbarFrame: main.frame, in: hostSelectionView.bounds)
        }
        updateSubToolbarPosition()
        if isBeautifyActive,
           let toolbarFrame = subToolbarAnchorFrame,
           let beautifySub = beautifySubToolbarView {
            beautifySub.frame = subToolbarRect(
                width: beautifySub.frame.width,
                height: beautifySub.frame.height,
                toolbarFrame: toolbarFrame,
                in: hostSelectionView.bounds
            )
        }
        let controls = [toolbarView, sideToolbarView, moreToolbarView, subToolbarView, beautifySubToolbarView]
        let frames: [NSRect] = controls.compactMap { view in
            guard let view, view.superview != nil, !view.isHidden else { return nil }
            return view.frame
        }
        if hostSelectionView.toolbarFrames != frames {
            hostSelectionView.toolbarFrames = frames
            selectionChromeOverlay?.needsDisplay = true
        }
        updateSelectionChromePresentation()
    }

    func updateSelectionChromePresentation() {
        let isVisible = shouldShowSelectionChrome
        selectionChromeOverlay?.isHidden = !isVisible
        selectionChromeOverlay?.update(
            rect: selectionViewRect,
            active: isVisible
        )
    }

    // MARK: - Move-selection drag handle

    /// Original selection rect captured at the moment the user pressed the
    /// move-selection drag handle. Per-frame deltas are applied against
    /// this so the rect doesn't drift if a frame is missed.
    var moveSelectionStartRect: NSRect?

    func handleMoveSelectionStart() {
        dismissMore()
        canvasView?.commitActiveTextEditing()
        moveSelectionStartRect = hostSelectionView?.currentSelectionRect ?? .zero
    }

    func handleMoveSelectionDrag(delta: CGSize) {
        guard let moveSelectionStartRect else { return }
        hostSelectionView?.moveByExternalDrag(
            deltaFromOriginal: delta,
            originalRect: moveSelectionStartRect
        )
    }

    func handleMoveSelectionEnd() {
        guard moveSelectionStartRect != nil else { return }
        hostSelectionView?.finalizeExternalDrag()
        moveSelectionStartRect = nil
    }
}

// MARK: - Main Toolbar View

let accentGreen = NSColor(red: 0, green: 212.0/255.0, blue: 106.0/255.0, alpha: 1.0)

#endif
