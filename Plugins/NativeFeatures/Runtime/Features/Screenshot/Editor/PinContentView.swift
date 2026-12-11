#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 PinLauncher.swift 按类型拆分。
import AppKit

final class PinContentView: NSView, NSDraggingSource { // swiftlint:disable:this type_body_length
    var image: NSImage? {
        didSet {
            prepareInteractivePreview(for: image)
            zoomScale = 1.0
            resetOCRSelection()
            needsDisplay = true
            needsLayout = true
            updateImageInteractionGeometry()
        }
    }

    weak var pinWindow: PinWindow?
    var importDisplayPreview: ImageDisplayPreview?

    private let baseImageSize: NSSize
    private let toolbar = PinToolbarView()
    private let ocrOverlay: OCRLineSelectionOverlayView
    private var zoomScale: CGFloat = 1.0 {
        didSet {
            toolbar.zoomScale = zoomScale
            needsDisplay = true
        }
    }

    private var interactivePreviewImage: NSImage?
    private var interactivePreviewGeneration = UUID()
    nonisolated(unsafe) var interactiveZoomEndTimer: Timer?
    nonisolated(unsafe) var windowAnimationTimer: Timer?
    private var windowAnimationGeneration = UUID()
    private var windowAnimationTargetFrame: NSRect?
    private var isZoomingInteractively = false {
        didSet {
            guard isZoomingInteractively != oldValue else { return }
            refreshOCROverlayVisibility()
            needsDisplay = true
            refreshToolbarVisibility(animated: true)
        }
    }

    private var isWindowAnimating = false {
        didSet {
            guard isWindowAnimating != oldValue else { return }
            refreshOCROverlayVisibility()
            needsDisplay = true
            refreshToolbarVisibility(animated: true)
        }
    }

    private var usesLowResolutionPreview: Bool {
        isZoomingInteractively || isWindowAnimating
    }

    private var normalizedImageContentRect = PinImageLayout.fullNormalizedContentRect
    private var dragTemporaryFileURLs: [ObjectIdentifier: URL] = [:]
    private var imageTrackingArea: NSTrackingArea?
    private var isToolbarVisible = false
    nonisolated(unsafe) var toolbarAutoHideTimer: Timer?
    private var toolbarIsSuppressedAfterAutoHide = false
    private var isOCRSelectionEnabled = false {
        didSet {
            toolbar.isOCRActive = isOCRSelectionEnabled
            refreshOCROverlayVisibility()
        }
    }

    private var hasOCRResult = false
    private var ocrProviderKind: OCRProviderKind?
    private var ocrRunID = UUID()
    private var ocrRecognitionTask: Task<Void, Never>?

    override var acceptsFirstResponder: Bool { true }

    override init(frame: NSRect) {
        baseImageSize = frame.size
        ocrOverlay = OCRLineSelectionOverlayView(imageSize: frame.size)
        super.init(frame: frame)
        setupOCROverlay()
        setupToolbar()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        interactiveZoomEndTimer?.invalidate()
        windowAnimationTimer?.invalidate()
        toolbarAutoHideTimer?.invalidate()
        ocrRecognitionTask?.cancel()
    }

    private func setupOCROverlay() {
        ocrOverlay.isHidden = true
        ocrOverlay.showsLineBoxes = false
        ocrOverlay.onSelectText = { text, lineIndices, isFinal in
            guard isFinal else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }

            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(trimmed, forType: .string)
            ScreenshotToast.show(
                message: lineIndices.count == 1 ? L10n.ocrLineCopied : L10n.ocrCopied,
                duration: 0.9
            )
        }
        addSubview(ocrOverlay)
    }

    private func setupToolbar() {
        toolbar.alphaValue = 0
        toolbar.isHidden = true

        toolbar.onEdit = { [weak self] in
            self?.editPinnedImage()
        }
        toolbar.onOCR = { [weak self] in
            self?.toggleOCRSelection()
        }
        toolbar.onCopy = { [weak self] in
            self?.copyPinnedImage()
        }
        toolbar.onDrag = { [weak self] event in
            self?.beginPinnedImageDrag(with: event)
        }
        toolbar.onResetZoom = { [weak self] in
            self?.resetZoomTo100Percent()
        }
        toolbar.onClose = { [weak self] in
            self?.pinWindow?.dismiss()
        }
        toolbar.onPointerEvent = { [weak self] in
            self?.refreshToolbarVisibility(animated: true)
        }
        toolbar.onScrollWheel = { [weak self] event in
            self?.handleScrollWheel(event, focusesAtEventLocation: false)
        }
        toolbar.onMagnify = { [weak self] event in
            self?.handleMagnify(event, focusesAtEventLocation: false)
        }
        addSubview(toolbar)
    }

    private func copyPinnedImage() {
        guard let image else { return }
        ClipboardManager.copyToClipboard(image: image)
        if SCDefaults.showCopyToast {
            ScreenshotToast.show()
        }
    }

    private func beginPinnedImageDrag(with event: NSEvent) {
        guard !usesLowResolutionPreview,
              let image,
              let payload = PinImageDragPayload.make(from: image)
        else {
            return
        }

        let location = convert(event.locationInWindow, from: nil)
        let imageSize = image.size
        let previewScale: CGFloat
        if imageSize.width > 0, imageSize.height > 0 {
            previewScale = min(1, 180 / imageSize.width, 120 / imageSize.height)
        } else {
            previewScale = 1
        }
        let previewSize = NSSize(
            width: max(1, imageSize.width * previewScale),
            height: max(1, imageSize.height * previewScale)
        )
        let draggingItem = NSDraggingItem(pasteboardWriter: payload.pasteboardItem)
        draggingItem.setDraggingFrame(
            NSRect(
                x: location.x - previewSize.width / 2,
                y: location.y - previewSize.height / 2,
                width: previewSize.width,
                height: previewSize.height
            ),
            contents: image
        )

        let session = beginDraggingSession(with: [draggingItem], event: event, source: self)
        session.draggingFormation = .none
        session.animatesToStartingPositionsOnCancelOrFail = true
        dragTemporaryFileURLs[ObjectIdentifier(session)] = payload.temporaryFileURL
    }

    private func editPinnedImage() {
        guard let image,
              let pinWindow,
              let controller = ScreenshotController.shared
        else {
            return
        }

        let imageForEditing = image.copy() as? NSImage ?? image
        guard let bitmap = imageForEditing.cgImagePreservingBacking() else { return }
        pinWindow.dismiss()
        controller.openEditor(bitmap)
    }

    private func prepareInteractivePreview(for image: NSImage?) {
        let generation = UUID()
        interactivePreviewGeneration = generation
        interactivePreviewImage = nil
        normalizedImageContentRect = PinImageLayout.fullNormalizedContentRect

        guard let image,
              let source = image.cgImagePreservingBacking()
        else { return }

        normalizedImageContentRect = PinImageLayout.normalizedContentRect(for: source)
        let logicalSize = image.size
        PinInteractivePreviewRenderer.makePreview(from: source) { [weak self] preview in
            guard let self,
                  self.interactivePreviewGeneration == generation,
                  let preview
            else { return }

            let previewImage = NSImage(cgImage: preview, size: logicalSize)
            self.interactivePreviewImage = previewImage
            if self.usesLowResolutionPreview {
                self.needsDisplay = true
            }
        }
    }

    private func beginInteractiveZoom() {
        interactiveZoomEndTimer?.invalidate()
        interactiveZoomEndTimer = nil
        if isWindowAnimating {
            finishWindowAnimationImmediately()
        }
        guard !isZoomingInteractively else { return }
        isZoomingInteractively = true
    }

    private func scheduleInteractiveZoomEnd() {
        interactiveZoomEndTimer?.invalidate()
        let timer = Timer(timeInterval: PinZoom.interactivePreviewEndDelay, repeats: false) { [weak self] _ in
            self?.finishInteractiveZoom()
        }
        RunLoop.main.add(timer, forMode: .common)
        interactiveZoomEndTimer = timer
    }

    private func finishInteractiveZoom() {
        interactiveZoomEndTimer?.invalidate()
        interactiveZoomEndTimer = nil
        guard isZoomingInteractively else { return }

        isZoomingInteractively = false
        finishWindowUpdate()
    }

    private func finishWindowUpdate() {
        updateImageInteractionGeometry()
        needsDisplay = true
        window?.displayIfNeeded()
    }

    private func animateWindow(to targetFrame: NSRect) {
        guard let window else {
            setFrameSize(targetFrame.size)
            return
        }

        cancelWindowAnimation()
        let startFrame = window.frame
        let frameDidChange = abs(targetFrame.width - startFrame.width) > 0.5 ||
            abs(targetFrame.height - startFrame.height) > 0.5 ||
            abs(targetFrame.minX - startFrame.minX) > 0.5 ||
            abs(targetFrame.minY - startFrame.minY) > 0.5
        guard frameDidChange else {
            window.setFrame(targetFrame, display: true, animate: false)
            finishWindowUpdate()
            return
        }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            window.setFrame(targetFrame, display: true, animate: false)
            finishWindowUpdate()
            return
        }

        let generation = UUID()
        windowAnimationGeneration = generation
        windowAnimationTargetFrame = targetFrame
        let startTime = ProcessInfo.processInfo.systemUptime
        isWindowAnimating = true

        let timer = Timer(
            timeInterval: PinZoom.windowAnimationFrameInterval,
            repeats: true
        ) { [weak self, weak window] timer in
            guard let self,
                  let window,
                  self.windowAnimationGeneration == generation
            else {
                timer.invalidate()
                return
            }

            let elapsed = ProcessInfo.processInfo.systemUptime - startTime
            let progress = min(max(elapsed / PinZoom.windowAnimationDuration, 0), 1)
            if progress >= 1 {
                timer.invalidate()
                self.windowAnimationTimer = nil
                self.windowAnimationTargetFrame = nil
                window.setFrame(targetFrame, display: false, animate: false)
                self.isWindowAnimating = false
                self.finishWindowUpdate()
                return
            }

            let easedProgress = progress * progress * (3 - 2 * progress)
            window.setFrame(
                Self.interpolate(
                    from: startFrame,
                    to: targetFrame,
                    progress: easedProgress
                ),
                display: false,
                animate: false
            )
            self.needsLayout = true
            self.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        RunLoop.main.add(timer, forMode: .common)
        windowAnimationTimer = timer
    }

    private func cancelWindowAnimation() {
        windowAnimationTimer?.invalidate()
        windowAnimationTimer = nil
        windowAnimationGeneration = UUID()
        windowAnimationTargetFrame = nil
        isWindowAnimating = false
    }

    private func finishWindowAnimationImmediately() {
        guard let targetFrame = windowAnimationTargetFrame,
              let window
        else {
            cancelWindowAnimation()
            return
        }

        windowAnimationTimer?.invalidate()
        windowAnimationTimer = nil
        windowAnimationGeneration = UUID()
        windowAnimationTargetFrame = nil
        window.setFrame(targetFrame, display: false, animate: false)
        isWindowAnimating = false
        finishWindowUpdate()
    }

    private static func interpolate(
        from start: CGFloat,
        to end: CGFloat,
        progress: Double
    ) -> CGFloat {
        start + (end - start) * CGFloat(progress)
    }

    private static func interpolate(
        from start: NSRect,
        to end: NSRect,
        progress: Double
    ) -> NSRect {
        NSRect(
            x: interpolate(from: start.minX, to: end.minX, progress: progress),
            y: interpolate(from: start.minY, to: end.minY, progress: progress),
            width: interpolate(from: start.width, to: end.width, progress: progress),
            height: interpolate(from: start.height, to: end.height, progress: progress)
        )
    }

    override func layout() {
        super.layout()
        updateToolbarFrame()
        updateOCROverlayFrame()
        updateImageTrackingArea()
        refreshToolbarVisibility(animated: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        updateImageTrackingArea()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshToolbarVisibility(animated: false)
    }

    private func updateOCROverlayFrame() {
        guard !usesLowResolutionPreview else { return }
        ocrOverlay.frame = imageRect()
        ocrOverlay.needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        if handleOCRKeyEquivalent(event) {
            return
        }
        switch event.keyCode {
        case 7: // X — close and clear the originating source.
            pinWindow?.dismissClearingSource()
        case 53: // Esc — close only.
            pinWindow?.dismiss()
        default:
            super.keyDown(with: event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleOCRKeyEquivalent(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Let the activation click reach `mouseDown` so a PIN window can be
    /// dragged immediately after the pointer returns from another app.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard !usesLowResolutionPreview else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard imageHoverRect().contains(point) else { return }

        if event.clickCount >= 2 {
            pinWindow?.dismiss()
            return
        }

        performPinWindowDrag(with: event)
    }

    private func performPinWindowDrag(with event: NSEvent) {
        pinWindow?.performDrag(with: event)
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .copy
    }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        guard let fileURL = dragTemporaryFileURLs.removeValue(
            forKey: ObjectIdentifier(session)
        ) else {
            return
        }
        PinImageDragPayload.removeTemporaryFile(at: fileURL)
    }

    override func scrollWheel(with event: NSEvent) {
        handleScrollWheel(event, focusesAtEventLocation: true)
    }

    private func handleScrollWheel(_ event: NSEvent, focusesAtEventLocation: Bool) {
        let shouldFinish = shouldFinishInteractiveZoom(for: event, includesMomentum: true)
        let delta = event.scrollingDeltaY
        guard delta != 0 else {
            if shouldFinish {
                finishInteractiveZoom()
            } else if isZoomingInteractively, event.phase.contains(.ended) {
                scheduleInteractiveZoomEnd()
            } else if isZoomingInteractively,
                      event.phase.contains(.stationary) ||
                      event.momentumPhase.contains(.began) ||
                      event.momentumPhase.contains(.changed) {
                beginInteractiveZoom()
            }
            super.scrollWheel(with: event)
            return
        }

        let normalizedDelta = event.hasPreciseScrollingDeltas ? delta : delta * 10
        let factor = pow(1 + PinZoom.wheelSensitivity, normalizedDelta)
        let proposedScale = zoomScale * factor
        if zoomScaleWillChange(to: proposedScale) {
            beginInteractiveZoom()
            if focusesAtEventLocation {
                zoomAtEventLocation(proposedScale, event: event)
            } else {
                setZoom(proposedScale)
            }
            if event.phase.isEmpty, event.momentumPhase.isEmpty {
                scheduleInteractiveZoomEnd()
            } else if event.phase.contains(.ended) {
                scheduleInteractiveZoomEnd()
            }
        } else if isZoomingInteractively, event.phase.contains(.stationary) {
            beginInteractiveZoom()
        }
        if shouldFinish {
            finishInteractiveZoom()
        }
    }

    override func magnify(with event: NSEvent) {
        handleMagnify(event, focusesAtEventLocation: true)
    }

    private func handleMagnify(_ event: NSEvent, focusesAtEventLocation: Bool) {
        let shouldFinish = shouldFinishInteractiveZoom(for: event, includesMomentum: false)
        let factor = max(0.1, 1 + event.magnification)
        let proposedScale = zoomScale * factor
        if zoomScaleWillChange(to: proposedScale) {
            beginInteractiveZoom()
            if focusesAtEventLocation {
                zoomAtEventLocation(proposedScale, event: event)
            } else {
                setZoom(proposedScale)
            }
            if event.phase.isEmpty {
                scheduleInteractiveZoomEnd()
            }
        } else if isZoomingInteractively, event.phase.contains(.stationary) {
            beginInteractiveZoom()
        }
        if shouldFinish {
            finishInteractiveZoom()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let image else { return }
        let context = NSGraphicsContext.current
        let oldInterpolation = context?.imageInterpolation
        context?.imageInterpolation = usesLowResolutionPreview ? .low : .high
        let rect = imageRect()
        if let preview = importDisplayPreview, let cgContext = context?.cgContext,
           cgContext.convertToDeviceSpace(rect).width <= CGFloat(preview.image.width),
           cgContext.convertToDeviceSpace(rect).height <= CGFloat(preview.image.height) {
            cgContext.saveGState()
            cgContext.interpolationQuality = .high
            cgContext.draw(preview.image, in: rect)
            cgContext.restoreGState()
        } else {
            let displayImage = usesLowResolutionPreview ? (interactivePreviewImage ?? image) : image
            displayImage.draw(in: rect)
        }
        if let oldInterpolation {
            context?.imageInterpolation = oldInterpolation
        }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        updateToolbarVisibility(for: event, animated: true)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        updateToolbarVisibility(for: event, animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        updateToolbarVisibility(for: event, animated: true)
    }

    private func resetZoomTo100Percent() {
        guard zoomScale != 1 || isZoomingInteractively || isWindowAnimating else { return }

        interactiveZoomEndTimer?.invalidate()
        interactiveZoomEndTimer = nil
        cancelWindowAnimation()
        let currentAnchorFrame = window?.frame
        isZoomingInteractively = false
        zoomScale = 1

        if let window,
           let currentAnchorFrame {
            let targetScreen = window.screen ?? NSScreen.main ?? NSScreen.screens.first
            let resetSize = windowSize(for: 1, on: targetScreen)
            var resetFrame = PinImageLayout.resizedFrame(
                from: currentAnchorFrame,
                to: resetSize
            )
            if let targetScreen {
                resetFrame = clampedWindowFrame(
                    resetFrame,
                    to: windowConstraintFrame(for: 1, on: targetScreen)
                )
            }
            animateWindow(to: resetFrame)
            return
        } else {
            setFrameSize(windowSize(for: 1))
        }

        finishWindowUpdate()
    }

    private func zoomScaleWillChange(to proposedScale: CGFloat) -> Bool {
        let clampedScale = min(max(proposedScale, PinZoom.minScale), PinZoom.maxScale)
        return abs(clampedScale - zoomScale) > 0.001
    }

    private func shouldFinishInteractiveZoom(
        for event: NSEvent,
        includesMomentum: Bool
    ) -> Bool {
        let gestureEnded = event.phase.contains(.ended) || event.phase.contains(.cancelled)
        guard includesMomentum else { return gestureEnded }

        let momentumEnded = event.momentumPhase.contains(.ended) ||
            event.momentumPhase.contains(.cancelled)
        return momentumEnded || event.phase.contains(.cancelled)
    }

    private func toggleOCRSelection() {
        guard image != nil else { return }
        if ocrProviderKind != SCDefaults.ocrProviderKind {
            resetOCRSelection()
            ocrProviderKind = SCDefaults.ocrProviderKind
        }
        if isOCRSelectionEnabled {
            isOCRSelectionEnabled = false
            return
        }

        if hasOCRResult, ocrOverlay.lines.isEmpty {
            ScreenshotToast.show(message: L10n.ocrNoText, duration: 0.9)
            return
        }

        window?.makeFirstResponder(self)
        isOCRSelectionEnabled = true
        startOCRRecognitionIfNeeded()
    }

    private func startOCRRecognitionIfNeeded() {
        guard !hasOCRResult, ocrRecognitionTask == nil, let image else { return }

        ScreenshotToast.show(message: L10n.ocrRecognizing, duration: 0.8)
        let runID = UUID()
        ocrRunID = runID
        let imageForOCR = image.copy() as? NSImage ?? image

        ocrRecognitionTask = Task { @MainActor [weak self] in
            let result: OCRResult
            do {
                result = try await OCRService.recognizeResult(image: imageForOCR)
            } catch {
                guard !Task.isCancelled, let self, self.ocrRunID == runID else { return }
                self.ocrRecognitionTask = nil
                self.isOCRSelectionEnabled = false
                ScreenshotToast.show(message: error.localizedDescription, duration: 2.5)
                return
            }
            guard !Task.isCancelled, let self, self.ocrRunID == runID else { return }
            self.ocrRecognitionTask = nil
            let lines = result.lines
            if lines.isEmpty, !result.text.isEmpty, let window = self.window,
               let screen = window.screen ?? NSScreen.main {
                self.isOCRSelectionEnabled = false
                OCRTranslatePanel.presentTextRecognition(image: imageForOCR, anchorRect: window.frame,
                                                         screen: screen, initialResult: result)
                return
            }
            self.hasOCRResult = true
            self.ocrOverlay.lines = lines
            if lines.isEmpty {
                if self.isOCRSelectionEnabled {
                    self.isOCRSelectionEnabled = false
                    ScreenshotToast.show(message: L10n.ocrNoText, duration: 0.9)
                }
            } else {
                self.refreshOCROverlayVisibility()
            }
        }
    }

    private func resetOCRSelection() {
        ocrRunID = UUID()
        ocrRecognitionTask?.cancel()
        ocrRecognitionTask = nil
        hasOCRResult = false
        isOCRSelectionEnabled = false
        ocrOverlay.lines = []
        refreshOCROverlayVisibility()
    }

    private func refreshOCROverlayVisibility() {
        if usesLowResolutionPreview {
            ocrOverlay.isHidden = true
            return
        }

        updateOCROverlayFrame()
        let showOverlay = isOCRSelectionEnabled && !ocrOverlay.lines.isEmpty
        ocrOverlay.showsLineBoxes = showOverlay
        ocrOverlay.isHidden = !showOverlay
    }

    private func handleOCRKeyEquivalent(_ event: NSEvent) -> Bool {
        guard isOCRSelectionEnabled,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command else {
            return false
        }

        switch event.charactersIgnoringModifiers {
        case "a":
            return ocrOverlay.selectAllText()
        case "c":
            guard ocrOverlay.copySelectedTextToClipboard() else { return false }
            ScreenshotToast.show(message: L10n.ocrCopied, duration: 0.9)
            return true
        default:
            return false
        }
    }

    private func zoomAtEventLocation(_ proposedScale: CGFloat, event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let unitPoint = imageUnitPoint(for: point) else {
            setZoom(proposedScale)
            return
        }

        setZoom(proposedScale, focusing: unitPoint)
    }

    private func setZoom(
        _ proposedScale: CGFloat,
        focusing unitPoint: NSPoint? = nil
    ) {
        let newScale = min(max(proposedScale, PinZoom.minScale), PinZoom.maxScale)
        guard abs(newScale - zoomScale) > 0.001 else { return }

        zoomScale = newScale
        resizeWindow(
            for: newScale,
            focusing: unitPoint
        )
        updateImageInteractionGeometry()
    }

    private func imageUnitPoint(for point: NSPoint) -> NSPoint? {
        let frame = imageRect()
        guard frame.width > 0,
              frame.height > 0,
              frame.contains(point)
        else { return nil }

        return NSPoint(
            x: min(max((point.x - frame.minX) / frame.width, 0), 1),
            y: min(max((point.y - frame.minY) / frame.height, 0), 1)
        )
    }

    private func imageRect() -> NSRect {
        bounds
    }

    private func scaledImageSize(for scale: CGFloat) -> NSSize {
        PinImageLayout.scaledSize(baseSize: baseImageSize, scale: scale)
    }

    private func windowSize(for scale: CGFloat, on _: NSScreen? = nil) -> NSSize {
        scaledImageSize(for: scale)
    }

    private func windowConstraintFrame(for _: CGFloat, on screen: NSScreen) -> NSRect {
        screen.visibleFrame
    }

    private func clampedWindowFrame(_ frame: NSRect, to visibleFrame: NSRect) -> NSRect {
        var clamped = frame
        let maxX = max(visibleFrame.minX, visibleFrame.maxX - clamped.width)
        let maxY = max(visibleFrame.minY, visibleFrame.maxY - clamped.height)
        clamped.origin.x = min(max(clamped.minX, visibleFrame.minX), maxX)
        clamped.origin.y = min(max(clamped.minY, visibleFrame.minY), maxY)
        return clamped
    }

    /// The image always fills the window. Trackpad zoom keeps the image point
    /// under the pointer stable; zooms without a pointer focus keep the
    /// window's top-left corner stable.
    private func resizeWindow(
        for scale: CGFloat,
        focusing unitPoint: NSPoint?
    ) {
        guard let window else {
            let targetSize = windowSize(for: scale)
            setFrameSize(targetSize)
            return
        }

        let targetSize = windowSize(for: scale, on: window.screen)
        window.setFrame(
            PinImageLayout.resizedFrame(
                from: window.frame,
                to: targetSize,
                focusing: unitPoint
            ),
            display: true,
            animate: false
        )
    }

    private func imageHoverRect() -> NSRect {
        guard image != nil else { return .zero }
        let rect = imageRect().intersection(bounds)
        guard !rect.isNull, rect.width > 0, rect.height > 0 else { return .zero }
        return rect
    }

    private func updateToolbarFrame() {
        let contentRect = PinImageLayout.contentRect(
            in: bounds,
            normalizedContentRect: normalizedImageContentRect
        )
        toolbar.frame = PinImageLayout.toolbarFrame(
            in: contentRect,
            preferredSize: NSSize(
                width: PinToolbarView.preferredWidth,
                height: PinToolbarView.preferredHeight
            )
        )
    }

    private func updateImageInteractionGeometry() {
        updateToolbarFrame()
        updateOCROverlayFrame()
        updateImageTrackingArea()
        refreshToolbarVisibility(animated: true)
    }

    private func updateImageTrackingArea() {
        if let imageTrackingArea {
            removeTrackingArea(imageTrackingArea)
            self.imageTrackingArea = nil
        }

        let rect = imageHoverRect()
        guard rect.width > 0, rect.height > 0 else {
            cancelToolbarAutoHide()
            toolbarIsSuppressedAfterAutoHide = false
            setToolbarVisible(false, animated: false)
            return
        }

        let area = NSTrackingArea(
            rect: rect,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        imageTrackingArea = area
    }

    private func updateToolbarVisibility(for event: NSEvent, animated: Bool) {
        let point = convert(event.locationInWindow, from: nil)
        updateToolbarHover(at: point, animated: animated)
    }

    private func refreshToolbarVisibility(animated: Bool) {
        guard let window else {
            cancelToolbarAutoHide()
            toolbarIsSuppressedAfterAutoHide = false
            setToolbarVisible(false, animated: false)
            return
        }

        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        updateToolbarHover(at: point, animated: animated)
    }

    private func updateToolbarHover(at point: NSPoint, animated: Bool) {
        if usesLowResolutionPreview {
            cancelToolbarAutoHide()
            toolbarIsSuppressedAfterAutoHide = false
            setToolbarVisible(true, animated: animated)
            return
        }

        let overImage = imageHoverRect().contains(point)
        let overToolbar = toolbar.frame.contains(point)

        guard overImage else {
            cancelToolbarAutoHide()
            toolbarIsSuppressedAfterAutoHide = false
            setToolbarVisible(false, animated: animated)
            return
        }

        if overToolbar {
            cancelToolbarAutoHide()
            toolbarIsSuppressedAfterAutoHide = false
            setToolbarVisible(true, animated: animated)
            return
        }

        // Hovering over the pinned image outside of the toolbar only keeps the
        // toolbar visible for a short time. Once that time expires the toolbar
        // stays hidden until the pointer reaches the toolbar region again.
        if toolbarIsSuppressedAfterAutoHide {
            setToolbarVisible(false, animated: animated)
            return
        }

        setToolbarVisible(true, animated: animated)
        scheduleToolbarAutoHideIfNeeded()
    }

    private func scheduleToolbarAutoHideIfNeeded() {
        guard toolbarAutoHideTimer == nil else { return }
        let timer = Timer(
            timeInterval: PinZoom.toolbarHoverDuration,
            repeats: false
        ) { [weak self] _ in
            self?.toolbarAutoHideTimer = nil
            self?.handleToolbarAutoHide()
        }
        RunLoop.main.add(timer, forMode: .common)
        toolbarAutoHideTimer = timer
    }

    private func handleToolbarAutoHide() {
        guard let window else {
            setToolbarVisible(false, animated: false)
            return
        }

        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let overImage = imageHoverRect().contains(point)
        let overToolbar = toolbar.frame.contains(point)
        guard overImage, !overToolbar else { return }

        toolbarIsSuppressedAfterAutoHide = true
        setToolbarVisible(false, animated: true)
    }

    private func cancelToolbarAutoHide() {
        toolbarAutoHideTimer?.invalidate()
        toolbarAutoHideTimer = nil
    }

    private func setToolbarVisible(_ visible: Bool, animated: Bool) {
        guard visible != isToolbarVisible else { return }
        isToolbarVisible = visible
        if visible {
            toolbar.isHidden = false
        }

        let finish = { [weak self] in
            guard let self, !self.isToolbarVisible else { return }
            self.toolbar.isHidden = true
        }
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = PinZoom.toolbarAnimationDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                toolbar.animator().alphaValue = visible ? 1 : 0
            } completionHandler: {
                finish()
            }
        } else {
            toolbar.alphaValue = visible ? 1 : 0
            finish()
        }
    }
}

#endif
