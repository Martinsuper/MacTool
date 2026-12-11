#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 EditWindowController 主体拆出的扩展（结构性拆分第二步）。
import AppKit
import Carbon
import QuartzCore
import UniformTypeIdentifiers

extension EditWindowController {
    // MARK: - Scroll Capture

    func toggleScrollCapture() {
        // Scroll capture only makes sense for live screen content; in
        // image-edit mode or clicked-window captures there's nothing to scroll.
        guard isScrollCaptureAllowed else { return }
        guard !isScrollCaptureFinalizing else { return }
        if canvasView?.hasPreviewImage == true { return }
        if isScrollCapturing {
            stopScrollCapture()
        } else {
            showScrollCaptureModeMenu()
        }
    }

    enum ScrollCaptureMode {
        case automatic
        case manual
    }

    func showScrollCaptureModeMenu() {
        canvasView?.commitActiveTextEditing()
        let menu = NSMenu()
        menu.autoenablesItems = false
        let selfRef = WeakBox(value: self)
        menu.addItem(ClosureMenuItem(title: L10n.scrollCaptureAutoScroll) {
            DispatchQueue.main.async {
                selfRef.value?.startScrollCapture(mode: .automatic)
            }
        })
        menu.addItem(ClosureMenuItem(title: L10n.scrollCaptureManualScroll) {
            DispatchQueue.main.async {
                selfRef.value?.startScrollCapture(mode: .manual)
            }
        })
        popUpToolbarMenu(menu, anchoredTo: .scrollCapture)
    }

    func startScrollCapture(mode: ScrollCaptureMode) {
        guard isScrollCaptureAllowed else { return }
        guard !isScrollCaptureBusy else { return }
        guard canvasView?.hasPreviewImage != true else { return }

        if isBeautifyActive {
            deactivateBeautify()
        }

        if mode == .automatic {
            // Automatic scroll posts synthetic events; without Accessibility
            // access capcap cannot move the target page.
            guard AutoScroller.isPermitted else {
                let screenBox = ScreenBox(screen: screen)
                MainActor.assumeIsolated { ScreenshotToast.show(message: L10n.autoScrollPermissionNeeded, on: screenBox.screen) }
                return
            }
        }

        isScrollCapturing = true
        activeTool = .none
        canvasView?.activeTool = .none
        toolbars.forEach { $0.updateSelection(tool: .none) }
        dismissEmojiPopover()
        subToolbarView?.removeFromSuperview()
        subToolbarView = nil
        toolbars.forEach { $0.setScrollCaptureActive(true) }
        hostSelectionView?.scrollCaptureActive = true
        updateEditorInteractionState()
        // The first SCK capture runs synchronously on the main thread inside
        // ScrollCapturer.init, blocking the run loop on a semaphore. Without
        // forcing the view to redraw + commit here, the window backing store
        // still shows the pre-scroll-capture chrome (green dashed border and
        // corner handles), which would appear baked into the first frame and
        // get carried into the stitched output.
        hostSelectionView?.display()
        CATransaction.flush()

        // Show the persistent hint inside the selection *before* the capturer
        // takes its first (synchronous) frame, then exclude its window from the
        // capture so it never bleeds into the stitched long screenshot.
        let hintText = mode == .automatic ? L10n.scrollCaptureHint : L10n.scrollCaptureManualHint
        let hintWindow = ScrollCaptureHintWindow(text: hintText)
        hintWindow.present(in: selectionRect)
        scrollCaptureHintWindow = hintWindow

        let capturer = ScrollCapturer(
            rect: captureRect,
            screen: screen,
            // Exclude the entire selection overlay, not just the hint. Its
            // dimming cutout can leave antialiased pixels at capture edges,
            // which become horizontal bands when frame bottoms are stitched.
            // This also protects the final asynchronous capture after the
            // selection view has returned to its ordinary drawing state.
            excludingWindowNumbers: Self.scrollCaptureExcludedWindowNumbers(
                selectionWindow: hostSelectionView?.window,
                hintWindow: hintWindow
            )
        )
        capturer.onPreviewUpdated = { [weak self] image in
            self?.updateScrollPreview(image)
        }
        scrollCapturer = capturer
        installScrollCaptureKeyMonitor()
        showScrollCaptureControl()
        toolbars.forEach { $0.isHidden = true }
        // The overlay stays click-through so scroll input reaches the page
        // underneath. Automatic mode drops the user's input through
        // AutoScroller's event tap; manual mode intentionally lets it pass.
        hostSelectionView?.window?.ignoresMouseEvents = true
        NSApp.deactivate()
        switch mode {
        case .automatic:
            startAutoScroll(capturer: capturer)
        case .manual:
            startManualScrollCapture(capturer: capturer)
        }
    }

    static func scrollCaptureExcludedWindowNumbers(
        selectionWindow: NSWindow?,
        hintWindow: NSWindow
    ) -> [CGWindowID] {
        [selectionWindow, hintWindow].compactMap { window in
            guard let window, window.windowNumber > 0 else { return nil }
            return CGWindowID(window.windowNumber)
        }
    }

    /// Runs constant-speed automatic scrolling over the capture region. The
    /// cursor is left unconstrained so the user can reach the stop button;
    /// the synthetic scroll events are aimed at the region by event location.
    func startAutoScroll(capturer: ScrollCapturer) {
        // Scroll ~15% of the capture height per step. Smaller steps give
        // ~85% inter-frame overlap, which keeps the Vision-based
        // translational image registration well inside its reliable range
        // even on pages with repetitive content or imperfectly-detected
        // sticky elements. Larger steps caused visible content skips in
        // testing.
        let stepPoints = max(60, min(180, selectionRect.height * 0.15))
        let center = CGPoint(x: captureRect.midX, y: captureRect.midY)

        let scroller = AutoScroller(
            centerPoint: center,
            blockingRect: captureRect,
            stepPixels: Int(stepPoints),
            onKeyPressed: { [weak self] in
                guard let self, self.isScrollCapturing else { return }
                self.stopScrollCapture()
            }
        )
        autoScroller = scroller
        scroller.start(
            captureStep: {
                switch capturer.captureSynchronously(expectedShiftPoints: stepPoints) {
                case .appended: return .progressed
                case .noNewContent: return .stalled
                case .atFrameLimit: return .finished
                }
            },
            onFinished: { [weak self] in
                guard let self, self.isScrollCapturing else { return }
                self.stopScrollCapture()
            }
        )
    }

    /// Samples the selected region while the user scrolls manually. Duplicate
    /// frames are ignored by `ScrollCapturer`, so steady polling gives the user
    /// a forgiving capture window without adding a second stitching path.
    func startManualScrollCapture(capturer: ScrollCapturer) {
        let timer = DispatchSource.makeTimerSource(
            queue: DispatchQueue(label: "capcap.manual-scroll-capture", qos: .userInitiated)
        )
        manualScrollCaptureTimer = timer
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(80))
        timer.setEventHandler { [weak capturer] in
            _ = capturer?.captureSynchronously(expectedShiftPoints: 0)
        }
        timer.resume()
    }

    func stopManualScrollCapture() {
        manualScrollCaptureTimer?.setEventHandler {}
        manualScrollCaptureTimer?.cancel()
        manualScrollCaptureTimer = nil
    }

    func stopScrollCapture() {
        guard isScrollCapturing else { return }
        isScrollCapturing = false
        isScrollCaptureFinalizing = true
        autoScroller?.stop()
        autoScroller = nil
        stopManualScrollCapture()
        removeScrollCaptureKeyMonitor()
        let finishingCapturer = scrollCapturer
        finishingCapturer?.onPreviewUpdated = nil
        scrollCapturer = nil
        scrollCaptureControlWindow?.dismiss()
        scrollCaptureControlWindow = nil
        scrollPreviewWindow?.dismiss()
        scrollPreviewWindow = nil
        scrollCaptureHintWindow?.dismiss()
        scrollCaptureHintWindow = nil
        hostSelectionView?.window?.ignoresMouseEvents = false
        hostSelectionView?.scrollCaptureActive = false
        hostSelectionView?.needsDisplay = true
        toolbars.forEach { $0.setScrollCaptureActive(false) }
        updateEditorInteractionState()
        updateCaptureActionAvailability()

        guard let finishingCapturer else {
            finishScrollCapture(stitchedImage: nil)
            return
        }
        finishingCapturer.stopAndStitch { [weak self] stitchedImage in
            self?.finishScrollCapture(stitchedImage: stitchedImage)
        }
    }

    func finishScrollCapture(stitchedImage: NSImage?) {
        guard isScrollCaptureFinalizing else { return }
        isScrollCaptureFinalizing = false

        guard let stitchedImage else {
            toolbars.forEach { $0.isHidden = false }
            updateEditorInteractionState()
            updateCaptureActionAvailability()
            bringEditorToFront()
            return
        }

        // Auto-scroll often over-shoots the end of a page, so route the
        // stitched result through crop mode before handing it to the editor.
        enterCropMode(with: stitchedImage)
    }
}

#endif
