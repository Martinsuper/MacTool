#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 EditWindowController 主体拆出的扩展（结构性拆分第二步）。
import AppKit
import Carbon
import QuartzCore
import UniformTypeIdentifiers

extension EditWindowController {
    func save() {
        guard !deferUntilWindowCaptureReady(.save) else { return }
        canvasView?.commitActiveTextEditing()
        guard let finalImage = currentCompositeImage() else { return }
        let quality = SCDefaults.screenshotSaveQuality

        if SCDefaults.askSaveLocation {
            let suggestedName = FilenameTemplate.imageFileName(
                for: finalImage,
                fileExtension: quality.fileExtension,
                consumeCounters: false
            )
            promptForScreenshotSaveLocation(suggestedName: suggestedName) { [weak self] chosen in
                guard let self else { return }
                guard let chosen else {
                    self.bringEditorToFront()
                    return
                }
                self.finishSave(image: finalImage, destinationOverride: chosen)
            }
            return
        }

        finishSave(image: finalImage, destinationOverride: nil)
    }

    /// Encode and write the screenshot. When `destinationOverride` is set (user
    /// picked a path in the save panel), write there; otherwise create a unique
    /// file under the configured screenshot directory.
    func finishSave(image finalImage: NSImage, destinationOverride: URL?) {
        let targetScreen = screen
        let focusReturn = onRequestFocusReturn
        let quality = SCDefaults.screenshotSaveQuality

        tearDown()
        onComplete(nil)

        if quality.usesLossyCompression {
            ScreenshotToast.show(message: L10n.screenshotQualityCompressingSave, on: targetScreen, duration: 600)
        }

        ImageOutputEncoder.encodeAsync(image: finalImage, quality: quality) { result in
            if quality.usesLossyCompression {
                ScreenshotToast.dismiss()
            }

            var shouldReturnFocus = true
            switch result {
            case .failure:
                ScreenshotToast.show(message: L10n.screenshotCompressionFailed, on: targetScreen, duration: 3.0)
            case .success(let output):
                do {
                    let destination: URL
                    if let destinationOverride {
                        destination = destinationOverride
                        try FileManager.default.createDirectory(
                            at: destination.deletingLastPathComponent(),
                            withIntermediateDirectories: true
                        )
                    } else {
                        let filename = FilenameTemplate.imageFileName(
                            for: finalImage,
                            fileExtension: output.fileExtension,
                            imageSize: output.pixelSize
                        )
                        destination = try SaveDestination.uniqueFile(
                            in: SCDefaults.screenshotSaveDirectory,
                            fileName: filename
                        )
                    }
                    try output.data.write(to: destination, options: .atomic)
                    let directoryPath = SaveDestination.displayPath(destination.deletingLastPathComponent())
                    ScreenshotToast.show(message: L10n.screenshotSaved(to: directoryPath), on: targetScreen)
                    if SCDefaults.autoRevealSavedFiles {
                        NSWorkspace.shared.activateFileViewerSelecting([destination])
                        shouldReturnFocus = false
                    }
                } catch {
                    ScreenshotToast.show(
                        message: L10n.screenshotSaveFailed(error.localizedDescription),
                        on: targetScreen,
                        duration: 3.5
                    )
                }
            }

            if shouldReturnFocus {
                focusReturn?()
            }
        }
    }

    /// Save panel for screenshots. Presented as a sheet on the overlay when
    /// possible so it appears above the capture chrome. Cancel keeps the editor open.
    func promptForScreenshotSaveLocation(
        suggestedName: String,
        completion: @escaping (URL?) -> Void
    ) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.directoryURL = SCDefaults.screenshotSaveDirectory
        panel.nameFieldStringValue = suggestedName

        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else {
                completion(nil)
                return
            }
            completion(url)
        }

        NSApp.activate(ignoringOtherApps: true)
        if let hostWindow = hostSelectionView?.window {
            panel.beginSheetModal(for: hostWindow, completionHandler: finish)
        } else {
            panel.begin(completionHandler: finish)
        }
    }

    func upload() {
        guard !deferUntilWindowCaptureReady(.upload) else { return }
        canvasView?.commitActiveTextEditing()
        guard let finalImage = currentCompositeImage() else { return }
        let targetScreen = screen
        tearDown()
        onComplete(nil)
        MainActor.assumeIsolated { UploadManager.shared.upload(image: finalImage, on: targetScreen) }
    }

    /// Text-recognition action: exits the selection/editor, then opens the OCR
    /// panel anchored to the original selection. Uses the raw capture (no
    /// annotations) so recognition is not polluted by drawn marks.
    func performOCR() {
        guard !deferUntilWindowCaptureReady(.ocr) else { return }
        canvasView?.commitActiveTextEditing()
        let baseImage = orientedBaseImageForOutput() ?? currentCompositeImage()
        let anchorRect = selectionRect
        let targetScreen = screen
        tearDown()
        onComplete(nil)
        guard let baseImage else { return }
        OCRTranslatePanel.presentTextRecognition(image: baseImage, anchorRect: anchorRect, screen: targetScreen)
    }

    func performQRCodeRecognition() {
        guard !deferUntilWindowCaptureReady(.qrCode) else { return }
        canvasView?.commitActiveTextEditing()
        dismissQRCodeOverlay()
        clearActiveToolForQRCodeRecognition()

        guard
            let canvasView,
            let hostSelectionView,
            let image = canvasView.resolveBaseImageForEditing() ?? currentCompositeImage(),
            let cgImage = image.cgImagePreservingBacking()
        else {
            ScreenshotToast.show(message: L10n.qrCodeNotFound, on: screen)
            return
        }

        qrCodeDetectionGeneration += 1
        let generation = qrCodeDetectionGeneration
        toolbars.forEach { $0.setActive(true, for: .qrCode) }

        DispatchQueue.global(qos: .userInitiated).async {
            let detections = QRCodeDetector.detect(in: cgImage)
            DispatchQueue.main.async { [weak self, weak canvasView, weak hostSelectionView] in
                guard let self,
                      let canvasView,
                      let hostSelectionView,
                      generation == self.qrCodeDetectionGeneration
                else { return }
                self.handleQRCodeDetections(
                    detections,
                    canvasView: canvasView,
                    hostSelectionView: hostSelectionView
                )
            }
        }
    }

    func clearActiveToolForQRCodeRecognition() {
        activeTool = .none
        canvasView?.activeTool = .none
        canvasView?.clearMultiSelection()
        toolbars.forEach { $0.updateSelection(tool: .none) }
        dismissEmojiPopover()
        subToolbarView?.removeFromSuperview()
        subToolbarView = nil
        updateEditorInteractionState()
        bringEditorToFront()
    }

    func handleQRCodeDetections(
        _ detections: [QRCodeDetection],
        canvasView: EditCanvasView,
        hostSelectionView: SelectionView
    ) {
        guard !detections.isEmpty else {
            dismissQRCodeOverlay()
            ScreenshotToast.show(message: L10n.qrCodeNotFound, on: screen)
            return
        }

        guard detections.count > 1 else {
            copyQRCodePayload(detections[0].payload)
            return
        }

        let choices = detections.map { detection in
            let canvasRect = canvasRect(
                fromNormalizedBoundingBox: detection.normalizedBoundingBox,
                in: canvasView.bounds
            )
            return QRCodeChoice(
                payload: detection.payload,
                anchorRect: canvasView.convert(canvasRect, to: hostSelectionView)
            )
        }

        let overlay = QRCodeChoiceOverlayView(
            frame: hostSelectionView.bounds,
            choices: choices
        ) { [weak self] choice in
            self?.copyQRCodePayload(choice.payload)
        }
        qrCodeOverlayView?.removeFromSuperview()
        qrCodeOverlayView = overlay
        hostSelectionView.addSubview(overlay)
        toolbars.forEach { $0.setActive(true, for: .qrCode) }
        bringEditorToFront()
    }

    func copyQRCodePayload(_ payload: String) {
        let targetScreen = screen
        ClipboardManager.copyToClipboard(text: payload)
        tearDown()
        onComplete(nil)
        ScreenshotToast.show(message: L10n.qrCodeCopied, on: targetScreen)
        requestFocusReturn()
    }

    func dismissQRCodeOverlay() {
        qrCodeDetectionGeneration += 1
        qrCodeOverlayView?.removeFromSuperview()
        qrCodeOverlayView = nil
        toolbars.forEach { $0.setActive(false, for: .qrCode) }
    }

    func canvasRect(fromNormalizedBoundingBox box: CGRect, in bounds: NSRect) -> NSRect {
        let standardized = box.standardized
        let minX = max(0, min(1, standardized.minX))
        let minY = max(0, min(1, standardized.minY))
        let maxX = max(0, min(1, standardized.maxX))
        let maxY = max(0, min(1, standardized.maxY))
        return NSRect(
            x: bounds.minX + minX * bounds.width,
            y: bounds.minY + minY * bounds.height,
            width: max(0, maxX - minX) * bounds.width,
            height: max(0, maxY - minY) * bounds.height
        )
    }

    /// Screenshot-translation action: uses OCR internally, but only shows the
    /// translated result to the user.
    func performScreenshotTranslation() {
        guard !deferUntilWindowCaptureReady(.screenshotTranslate) else { return }
        canvasView?.commitActiveTextEditing()
        let baseImage = orientedBaseImageForOutput() ?? currentCompositeImage()
        let anchorRect = selectionRect
        let targetScreen = screen
        tearDown()
        onComplete(nil)
        guard let baseImage else { return }
        OCRTranslatePanel.presentScreenshotTranslation(image: baseImage, anchorRect: anchorRect, screen: targetScreen)
    }

    func pin() {
        guard !deferUntilWindowCaptureReady(.pin) else { return }
        canvasView?.commitActiveTextEditing()
        guard let finalImage = currentCompositeImage() else { return }

        PinLauncher.pin(image: finalImage, at: selectionRect.origin)

        tearDown()
        onComplete(nil) // Don't copy to clipboard for pin
    }

    func record() {
        guard let onRecordingSelection else { return }
        canvasView?.commitActiveTextEditing()
        let rect = selectionRect
        let targetScreen = screen
        tearDown()
        onComplete(nil)
        onRecordingSelection(rect, targetScreen)
    }

    func close() {
        tearDown()
        onComplete(nil)
        requestFocusReturn()
    }
}

#endif
