#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 EditWindowController 主体拆出的扩展（结构性拆分第二步）。
import AppKit
import Carbon
import QuartzCore
import UniformTypeIdentifiers

extension EditWindowController {
    // MARK: - Image Rotation

    func showRotationSubToolbar() {
        guard !isScrollCaptureBusy, !isCropping,
              let hostSelectionView, let toolbarFrame = subToolbarAnchorFrame else { return }
        if subToolbarView is RotationSubToolbar {
            showSubToolbar(for: activeTool)
            return
        }
        selectTool(.none)
        let view = RotationSubToolbar(frame: subToolbarRect(
            width: 92, height: 36, toolbarFrame: toolbarFrame,
            in: hostSelectionView.bounds, offset: isBeautifyActive ? 40 : 0
        ))
        view.onRotate = { [weak self] clockwise in self?.rotateImage(clockwise: clockwise) }
        styleFloatingHUD(view)
        subToolbarView = view
        hostSelectionView.addSubview(view)
        toolbars.forEach { $0.setActive(true, for: .rotate) }
        repositionFloatingChrome()
    }

    func rotateImage(clockwise: Bool) {
        guard !isScrollCaptureBusy, !isCropping, let canvasView else { return }
        canvasView.commitActiveTextEditing()
        dismissQRCodeOverlay()
        // A screen selection becomes a fixed image at the first rotation.
        // Never recapture the desktop underneath the rotated document.
        if overrideBaseImage == nil, !canvasView.hasPreviewImage {
            guard let image = canvasView.resolveBaseImageForEditing() else { return }
            overrideBaseImage = image
            overrideBaseImageCropRect = NSRect(origin: .zero, size: image.size)
            croppedOverrideBaseImage = image
            canvasView.overrideBaseImage = image
        }
        canvasView.rotateImage(clockwise: clockwise)
    }

    func layoutRotatedImage() {
        guard let canvasView, let hostSelectionView, let hostWindow = hostSelectionView.window else { return }
        dismissQRCodeOverlay()
        let orientedSize = canvasView.imageRotation.orientedSize(canvasView.bounds.size)
        guard orientedSize.width > 0, orientedSize.height > 0 else { return }
        let visibleRect = NSRect(
            x: screen.visibleFrame.minX - screen.frame.minX,
            y: screen.visibleFrame.minY - screen.frame.minY,
            width: screen.visibleFrame.width, height: screen.visibleFrame.height
        )
        let scale = min(1, floor(visibleRect.width * 0.70) / orientedSize.width)
        canvasView.setPresentationScale(scale)
        let displaySize = canvasView.orientedDisplaySize
        let viewportSize = NSSize(
            width: displaySize.width,
            height: min(displaySize.height, max(1, visibleRect.height - 120))
        )
        let origin = NSPoint(
            x: max(visibleRect.minX, min(selectionViewRect.midX - viewportSize.width / 2, visibleRect.maxX - viewportSize.width)),
            y: max(visibleRect.minY, min(selectionViewRect.midY - viewportSize.height / 2, visibleRect.maxY - viewportSize.height))
        )
        selectionViewRect = NSRect(origin: origin, size: viewportSize)
        selectionRect = hostWindow.convertToScreen(hostSelectionView.convert(selectionViewRect, to: nil))
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        captureRect = CGRect(x: selectionRect.minX, y: primaryHeight - selectionRect.maxY,
                             width: selectionRect.width, height: selectionRect.height)
        hostSelectionView.updateSelectionRect(selectionViewRect)
        hostSelectionView.selectionLocked = true
        if let source = overrideBaseImage, let crop = overrideBaseImageCropRect {
            let rotation = canvasView.imageRotation
            let orientedCrop = crop.applying(rotation.transform(for: source.size))
            let fullSize = rotation.orientedSize(source.size)
            let sourceScale = displaySize.width / orientedCrop.width
            hostSelectionView.selectionAdjustmentBounds = NSRect(
                x: origin.x - orientedCrop.minX * sourceScale,
                y: origin.y - orientedCrop.minY * sourceScale,
                width: fullSize.width * sourceScale,
                height: fullSize.height * sourceScale
            ).intersection(visibleRect)
        }
        if let image = canvasView.resolveBaseImageForEditing() {
            hostSelectionView.selectionSizeLabelOverride = Self.sizeLabelText(
                for: canvasView.imageRotation.orientedSize(image.size)
            )
        }
        beautifyContainerView?.canvasSizeDidChange()
        updateCanvasFrameForBeautify()
        updateEditorInteractionState()
        updateCaptureActionAvailability()
        repositionFloatingChrome()
    }
}

#endif
