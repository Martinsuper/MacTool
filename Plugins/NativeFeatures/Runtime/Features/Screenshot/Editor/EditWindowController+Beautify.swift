#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 EditWindowController 主体拆出的扩展（结构性拆分第二步）。
import AppKit
import Carbon
import QuartzCore
import UniformTypeIdentifiers

extension EditWindowController {
    // MARK: - Beautify

    func toggleBeautify() {
        dismissQRCodeOverlay()
        if isBeautifyActive {
            deactivateBeautify()
        } else {
            activateBeautify()
        }
        // Session teardown and scroll capture can disable beautify temporarily
        // Only an explicit toggle changes the preference for the next editor
        SCDefaults.lastBeautifyEnabled = isBeautifyActive
    }

    func activateBeautify() {
        guard let canvasView, let container = beautifyContainerView else {
            return
        }
        let preset = BeautifyPreset.defaultPreset

        // Beautify and annotation tools coexist — don't clear the active tool.

        // The canvas draws its content (previewImage or externalBaseImage)
        // inside the beautify card. Normal selections use a fixed card clip;
        // clicked-window captures use the window's own rounded alpha mask.
        canvasView.beautifyCornerRadius = isWindowCapture ? nil : BeautifyRenderer.innerCornerRadius
        if canvasView.previewImage == nil, canvasView.externalBaseImage == nil {
            canvasView.externalBaseImage = windowShapedBaseImage(
                from: canvasView.resolveBaseImageForEditing()
            )
        }

        currentBeautifyPreset = preset
        if preset.isWallpaper {
            container.wallpaperImage = nil
            loadBeautifyWallpaper(presetID: preset.id)
        }
        container.setBeautify(preset: preset)
        container.setShadowSize(currentBeautifyShadowSize)
        isBeautifyActive = true
        toolbars.forEach { $0.setBeautifyActive(true) }
        showBeautifySubToolbar(selecting: preset)
        SCDefaults.lastBeautifyPresetID = preset.id

        updateCanvasFrameForBeautify()
        repositionFloatingChrome()
        updateEditorInteractionState()
        canvasView.needsDisplay = true
        bringEditorToFront()
    }

    func deactivateBeautify() {
        guard let canvasView, let container = beautifyContainerView else {
            return
        }
        dismissBeautifyPresetPopover()
        finishBeautifyShadowSizeAdjustment(repositionChrome: false)
        currentBeautifyPreset = nil

        canvasView.beautifyCornerRadius = nil
        canvasView.externalBaseImage = nil

        container.setBeautify(preset: nil)
        isBeautifyActive = false
        toolbars.forEach { $0.setBeautifyActive(false) }
        beautifySubToolbarView?.removeFromSuperview()
        beautifySubToolbarView = nil

        updateCanvasFrameForBeautify()
        repositionFloatingChrome()
        updateEditorInteractionState()
        canvasView.needsDisplay = true
        bringEditorToFront()
    }

    func applyBeautifyPreset(_ preset: BeautifyPreset) {
        guard let container = beautifyContainerView else {
            return
        }
        currentBeautifyPreset = preset

        if preset.isWallpaper {
            container.wallpaperImage = nil
            loadBeautifyWallpaper(presetID: preset.id)
        } else {
            container.wallpaperImage = nil
        }

        container.setBeautify(preset: preset)
        SCDefaults.lastBeautifyPresetID = preset.id
        beautifySubToolbarView?.currentPresetID = preset.id
        canvasView?.needsDisplay = true
        updateCanvasFrameForBeautify()
        repositionFloatingChrome()
    }

    func applyBeautifyShadowSize(_ size: CGFloat) {
        let size = BeautifyRenderer.normalizedShadowSize(size)
        guard currentBeautifyShadowSize != size else { return }
        let scrollOrigin = canvasScrollView?.contentView.bounds.origin
        currentBeautifyShadowSize = size
        if !isAdjustingBeautifyShadowSize {
            SCDefaults.lastBeautifyShadowSize = Double(size)
        }
        beautifyContainerView?.setShadowSize(currentBeautifyShadowSize)
        updateCanvasFrameForBeautify(preservingScrollOrigin: scrollOrigin)
        repositionFloatingChrome()
    }

    func finishBeautifyShadowSizeAdjustment(repositionChrome: Bool = true) {
        guard isAdjustingBeautifyShadowSize else { return }
        isAdjustingBeautifyShadowSize = false
        SCDefaults.lastBeautifyShadowSize = Double(currentBeautifyShadowSize)
        if repositionChrome {
            repositionFloatingChrome()
        }
    }

    func loadBeautifyWallpaper(presetID: String) {
        BeautifyRenderer.loadWallpaperImage(for: screen) { [weak self] image in
            guard let self else { return }
            guard self.isBeautifyActive,
                  self.currentBeautifyPreset?.id == presetID,
                  self.currentBeautifyPreset?.isWallpaper == true else {
                return
            }
            self.beautifyContainerView?.wallpaperImage = image
            self.beautifyContainerView?.needsDisplay = true
            self.canvasView?.needsDisplay = true
        }
    }

    func showBeautifySubToolbar(selecting preset: BeautifyPreset) {
        guard let hostSelectionView, let toolbarFrame = subToolbarAnchorFrame else {
            return
        }

        dismissBeautifyPresetPopover()
        finishBeautifyShadowSizeAdjustment(repositionChrome: false)
        beautifySubToolbarView?.removeFromSuperview()

        let toolbarPresets = BeautifyPreset.toolbarPresets(
            preferredIDs: beautifyToolbarPresetIDs
        )
        let width = BeautifySubToolbar.preferredWidth(presetCount: toolbarPresets.count)
        let height: CGFloat = 36
        let subRect = subToolbarRect(
            width: width,
            height: height,
            toolbarFrame: toolbarFrame,
            in: hostSelectionView.bounds
        )

        let screenBox = ScreenBox(screen: screen)
        let shadowSize = currentBeautifyShadowSize
        let view = MainActor.assumeIsolated {
            // screenBox 内为非可选 screen 的盒子拷贝，此处强制解包安全。
            BeautifySubToolbar(
                frame: subRect,
                presets: toolbarPresets,
                screen: screenBox.screen!,
                initialShadowSize: shadowSize
            )
        }
        view.currentPresetID = preset.id
        view.onPresetSelected = { [weak self] selected in
            self?.dismissBeautifyPresetPopover()
            self?.applyBeautifyPreset(selected)
        }
        view.onMoreRequested = { [weak self, weak view] anchor in
            self?.showBeautifyPresetPicker(anchoredTo: anchor, subToolbar: view)
        }
        view.onShadowSizeChanged = { [weak self] size in
            self?.applyBeautifyShadowSize(size)
        }
        view.onShadowSizeEditingBegan = { [weak self] in
            self?.isAdjustingBeautifyShadowSize = true
        }
        view.onShadowSizeEditingEnded = { [weak self] in
            self?.finishBeautifyShadowSizeAdjustment()
        }
        styleFloatingHUD(view)
        hostSelectionView.addSubview(view)
        beautifySubToolbarView = view
    }

    func showBeautifyPresetPicker(
        anchoredTo anchor: NSView,
        subToolbar: BeautifySubToolbar?
    ) {
        dismissEmojiPopover()
        dismissBeautifyPresetPopover()

        let toolbarPresets = subToolbar?.presets ?? BeautifyPreset.toolbarPresets(
            preferredIDs: beautifyToolbarPresetIDs
        )
        let pickerPresets = BeautifyPreset.pickerPresets(
            excluding: toolbarPresets
        )
        let pickerSize = BeautifyPresetPickerView.preferredSize(
            itemCount: pickerPresets.count
        )
        let pickerScreenBox = ScreenBox(screen: screen)
        let selectedPresetID = currentBeautifyPreset?.id
        let picker = MainActor.assumeIsolated {
            BeautifyPresetPickerView(
                frame: NSRect(origin: .zero, size: pickerSize),
                presets: pickerPresets,
                screen: pickerScreenBox.screen!,
                selectedPresetID: selectedPresetID
            )
        }
        picker.onPresetSelected = { [weak self, weak subToolbar] preset in
            self?.promoteBeautifyPresetToToolbar(preset, subToolbar: subToolbar)
            self?.applyBeautifyPreset(preset)
            self?.dismissBeautifyPresetPopover()
        }

        let viewController = NSViewController()
        viewController.view = picker

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = pickerSize
        popover.contentViewController = viewController
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        beautifyPresetPopover = popover
    }

    func promoteBeautifyPresetToToolbar(
        _ preset: BeautifyPreset,
        subToolbar: BeautifySubToolbar?
    ) {
        beautifyToolbarPresetIDs = BeautifyPreset.promotedToolbarPresetIDs(
            selecting: preset.id,
            currentIDs: beautifyToolbarPresetIDs
        )
        SCDefaults.beautifyToolbarPresetIDs = beautifyToolbarPresetIDs
        subToolbar?.updatePresets(
            BeautifyPreset.toolbarPresets(preferredIDs: beautifyToolbarPresetIDs)
        )
        subToolbar?.currentPresetID = preset.id
    }

    func updateCanvasFrameForBeautify(preservingScrollOrigin scrollOrigin: NSPoint? = nil) {
        guard
            let canvasView,
            let canvasScrollView,
            let hostSelectionView,
            let container = beautifyContainerView
        else {
            return
        }

        let frame = isBeautifyActive
            ? outerVisualRect(in: hostSelectionView.bounds)
            : selectionViewRect
        if canvasScrollView.frame != frame {
            canvasScrollView.frame = frame
        }

        if let scrollOrigin {
            updateCanvasScrollAvailability()
            let clipView = canvasScrollView.contentView
            var bounds = clipView.bounds
            bounds.origin = scrollOrigin
            let origin = clipView.constrainBoundsRect(bounds).origin
            if clipView.bounds.origin != origin {
                clipView.scroll(to: origin)
                canvasScrollView.reflectScrolledClipView(clipView)
            }
        } else {
            resetCanvasScrollPosition()
        }
        container.needsDisplay = true
        canvasView.needsDisplay = true
    }

    var isCanvasTallerThanViewport: Bool {
        guard let scrollView = canvasScrollView, let documentView = scrollView.documentView else {
            return false
        }
        return documentView.frame.height > scrollView.contentView.bounds.height + 0.5
    }

    func updateCanvasScrollAvailability() {
        guard let scrollView = canvasScrollView, let documentView = scrollView.documentView else {
            return
        }
        let needsVerticalScroller = documentView.frame.height > scrollView.contentView.bounds.height + 0.5
        if scrollView.hasVerticalScroller != needsVerticalScroller {
            scrollView.hasVerticalScroller = needsVerticalScroller
        }
    }

    func resetCanvasScrollPosition() {
        guard let scrollView = canvasScrollView else { return }
        updateCanvasScrollAvailability()
        if isCanvasTallerThanViewport {
            scrollView.scrollToTop()
        } else {
            scrollView.contentView.setBoundsOrigin(.zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    /// The on-screen rect of the canvas/scroll view. When beautify is on this
    /// is the outer (gradient + inner image) rect, anchored so the inner
    /// image stays exactly where the user drew the selection — the gradient
    /// is allowed to spill past the screen edges rather than shifting the
    /// inner image to fit. The `bounds` parameter is kept for call-site
    /// symmetry; it isn't read here.
    func outerVisualRect(in bounds: NSRect) -> NSRect {
        _ = bounds
        guard isBeautifyActive, let container = beautifyContainerView else {
            return selectionViewRect
        }
        let outer = container.outerSize
        guard outer.width > 0, outer.height > 0 else {
            return selectionViewRect
        }
        let padding = container.contentPadding
        // Compare content with the stable selection viewport. The scroll view
        // still has its previous size while a new margin is being applied.
        if container.innerImageSize.height > selectionViewRect.height + 0.5 {
            return NSRect(
                x: selectionViewRect.minX - padding.left,
                y: selectionViewRect.minY - padding.bottom,
                width: selectionViewRect.width + padding.left + padding.right,
                height: selectionViewRect.height + padding.top + padding.bottom
            )
        }
        return NSRect(
            x: selectionViewRect.minX - padding.left,
            y: selectionViewRect.minY - padding.bottom,
            width: outer.width,
            height: outer.height
        )
    }
}

#endif
