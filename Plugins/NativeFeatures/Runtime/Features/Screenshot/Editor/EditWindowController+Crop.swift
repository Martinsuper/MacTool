#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 EditWindowController 主体拆出的扩展（结构性拆分第二步）。
import AppKit
import Carbon
import QuartzCore
import UniformTypeIdentifiers

extension EditWindowController {
    // MARK: - Crop Mode

    /// Shows the stitched long screenshot scaled to fit, with a top/bottom
    /// crop overlay. The editor stays hidden underneath until confirmed.
    func enterCropMode(with image: NSImage) {
        guard let hostSelectionView else {
            // Defensive: no host view means the editor was already torn down.
            finishCropFallback(with: image)
            return
        }

        isCropping = true
        activeTool = .none
        canvasView?.activeTool = .none
        toolbars.forEach { $0.updateSelection(tool: .none) }
        toolbars.forEach { $0.isHidden = true }
        selectionChromeOverlay?.isHidden = true

        let cropView = ScrollCropView(frame: hostSelectionView.bounds, image: image)
        cropView.autoresizingMask = [.width, .height]
        hostSelectionView.addSubview(cropView)
        scrollCropView = cropView

        showCropControl()
        bringEditorToFront()
        // 编辑器仅在主线程使用，盒子将 NSScreen 留在主区域内传递。
        let toastScreenBox = ScreenBox(screen: screen)
        MainActor.assumeIsolated { ScreenshotToast.show(message: L10n.cropLongScreenshotHint, on: toastScreenBox.screen) }
    }

    /// Skips crop mode and drops the image straight into the editor — only
    /// used when there is no host view to host the crop overlay.
    func finishCropFallback(with image: NSImage) {
        loadScrollCaptureImageIntoEditor(image)
        toolbars.forEach { $0.isHidden = false }
        bringEditorToFront()
    }

    func confirmCrop() {
        guard isCropping, let cropView = scrollCropView else {
            exitCropMode()
            return
        }

        let cropped = cropView.croppedImage()
        exitCropMode()
        loadScrollCaptureImageIntoEditor(cropped)
        let mergedScreenBox = ScreenBox(screen: screen)
        MainActor.assumeIsolated { ScreenshotToast.show(message: L10n.mergedLongScreenshot, on: mergedScreenBox.screen) }
    }

    func loadScrollCaptureImageIntoEditor(_ image: NSImage) {
        canvasView?.loadPreviewImage(image)
        hostSelectionView?.selectionSizeLabelOverride = Self.sizeLabelText(for: image.size)
        beautifyContainerView?.canvasSizeDidChange()
        updateCanvasScrollAvailability()
        canvasScrollView?.scrollToTop()
        updateEditorInteractionState()
        updateCaptureActionAvailability()
    }

    static func sizeLabelText(for size: NSSize) -> String? {
        guard size.width > 0, size.height > 0 else { return nil }
        return "\(Int(size.width.rounded())) x \(Int(size.height.rounded()))"
    }

    func exitCropMode() {
        isCropping = false
        scrollCropView?.removeFromSuperview()
        scrollCropView = nil
        scrollCropControlWindow?.dismiss()
        scrollCropControlWindow = nil
        selectionChromeOverlay?.isHidden = false
        toolbars.forEach { $0.isHidden = false }
        bringEditorToFront()
    }

    func showCropControl() {
        // ScrollCropControlWindow 为主线程隔离的面板类型，在主区域内构造以免发送闭包跨域。
        let controlScreenBox = ScreenBox(screen: screen)
        let selfRef = WeakBox(value: self)
        let controlWindow = MainActor.assumeIsolated {
            ScrollCropControlWindow(
                onConfirm: { selfRef.value?.confirmCrop() }
            )
        }
        MainActor.assumeIsolated { controlWindow.positionAtBottom(of: controlScreenBox.screen!) }
        scrollCropControlWindow = controlWindow
        controlWindow.orderFrontRegardless()
    }
}

#endif
