#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 EditWindowController.swift 拆分（结构性拆分，消除单文件巨型类型堆叠）；
//  类型可见性由 file-private 放宽为 internal 以跨文件引用。
import AppKit
import Carbon
import QuartzCore
import UniformTypeIdentifiers


// MARK: - Beautify Sub-toolbar

class BeautifySubToolbar: NSView {
    var onPresetSelected: ((BeautifyPreset) -> Void)?
    var onMoreRequested: ((NSView) -> Void)?
    var currentPresetID: String? {
        didSet { updateSelection() }
    }

    var onShadowSizeChanged: ((CGFloat) -> Void)?
    var onShadowSizeEditingBegan: (() -> Void)?
    var onShadowSizeEditingEnded: (() -> Void)?

    private var swatchButtons: [BeautifySwatchView] = []
    private(set) var presets: [BeautifyPreset]
    private let initialShadowSize: CGFloat
    private let screen: NSScreen
    private let moreButton = MoreOptionsButton(
        frame: .zero,
        toolTip: L10n.tipMoreBeautifyPresets
    )
    private var shadowSizeSlider: HUDSlider?
    private let swatchDiameter: CGFloat = BeautifySubToolbar.swatchDiameter
    private let swatchSpacing: CGFloat = BeautifySubToolbar.swatchSpacing
    private let innerPadding: CGFloat = BeautifySubToolbar.innerPadding
    private let sliderWidth: CGFloat = BeautifySubToolbar.sliderWidth
    private let sliderHeight: CGFloat = BeautifySubToolbar.sliderHeight

    private static let swatchDiameter: CGFloat = 24
    private static let swatchSpacing: CGFloat = 8
    private static let innerPadding: CGFloat = 12
    private static let sectionGap: CGFloat = 6
    private static let separatorWidth: CGFloat = 1
    private static let moreButtonSize: CGFloat = 30
    private static let sliderWidth: CGFloat = 120
    private static let sliderHeight: CGFloat = 20
    private static let trailingPadding: CGFloat = 12

    init(
        frame: NSRect,
        presets: [BeautifyPreset],
        screen: NSScreen,
        initialShadowSize: CGFloat = BeautifyRenderer.shadowSizeDefault
    ) {
        self.presets = presets
        self.screen = screen
        self.initialShadowSize = initialShadowSize
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    static func preferredWidth(presetCount: Int) -> CGFloat {
        let swatches = CGFloat(presetCount) * swatchDiameter
            + CGFloat(max(presetCount - 1, 0)) * swatchSpacing
        let moreButtonSection = sectionGap + moreButtonSize
        let separatedSlider = sectionGap + separatorWidth + sectionGap
            + sliderWidth
        return innerPadding + swatches + moreButtonSection + separatedSlider
            + trailingPadding
    }

    private func setup() {
        rebuildSwatches()

        var x = innerPadding
            + CGFloat(presets.count) * swatchDiameter
            + CGFloat(max(presets.count - 1, 0)) * swatchSpacing
        let midY = bounds.midY
        x += Self.sectionGap

        moreButton.frame = NSRect(
            x: x,
            y: midY - Self.moreButtonSize / 2,
            width: Self.moreButtonSize,
            height: Self.moreButtonSize
        )
        moreButton.target = self
        moreButton.action = #selector(showMorePresets)
        addSubview(moreButton)
        x = addSeparator(after: moreButton.frame.maxX)

        let slider = HUDSlider(
            value: Double(initialShadowSize),
            minValue: Double(BeautifyRenderer.shadowSizeMin),
            maxValue: Double(BeautifyRenderer.shadowSizeMax),
            target: self,
            action: #selector(shadowSizeSliderChanged(_:))
        )
        slider.isContinuous = true
        slider.frame = NSRect(
            x: x,
            y: midY - sliderHeight / 2,
            width: sliderWidth,
            height: sliderHeight
        )
        slider.toolTip = L10n.beautifyShadowSizeHint
        slider.setAccessibilityLabel(L10n.shadowSizeLabel)
        slider.onEditingBegan = { [weak self] in self?.onShadowSizeEditingBegan?() }
        slider.onEditingEnded = { [weak self] in self?.onShadowSizeEditingEnded?() }
        addSubview(slider)
        shadowSizeSlider = slider

        updateSelection()
    }

    func updatePresets(_ presets: [BeautifyPreset]) {
        self.presets = presets
        rebuildSwatches()
    }

    private func rebuildSwatches() {
        for swatch in swatchButtons {
            swatch.removeFromSuperview()
        }
        swatchButtons.removeAll()

        var x: CGFloat = innerPadding
        let midY = bounds.midY
        for (index, preset) in presets.enumerated() {
            let rect = NSRect(
                x: x,
                y: midY - swatchDiameter / 2,
                width: swatchDiameter,
                height: swatchDiameter
            )
            let swatch = BeautifySwatchView(
                frame: rect,
                preset: preset,
                isSelected: preset.id == currentPresetID
            )
            swatch.itemIndex = index
            if preset.isWallpaper {
                BeautifyRenderer.loadWallpaperImage(for: screen) { [weak swatch] image in
                    swatch?.wallpaperThumbnail = image
                }
            }
            let click = NSClickGestureRecognizer(target: self, action: #selector(swatchTapped(_:)))
            swatch.addGestureRecognizer(click)
            addSubview(swatch)
            swatchButtons.append(swatch)
            x += swatchDiameter + swatchSpacing
        }
        updateSelection()
    }

    private func addSeparator(after rightEdge: CGFloat) -> CGFloat {
        let separatorX = rightEdge + Self.sectionGap
        let separator = AdaptiveSeparatorView(
            frame: NSRect(
                x: separatorX,
                y: 6,
                width: Self.separatorWidth,
                height: bounds.height - 12
            )
        )
        addSubview(separator)
        return separatorX + Self.separatorWidth + Self.sectionGap
    }

    @objc private func swatchTapped(_ gesture: NSGestureRecognizer) {
        guard let view = gesture.view as? BeautifySwatchView else { return }
        let index = view.itemIndex
        guard index < presets.count else { return }
        let preset = presets[index]
        currentPresetID = preset.id
        onPresetSelected?(preset)
    }

    @objc private func shadowSizeSliderChanged(_ sender: HUDSlider) {
        let clamped = max(
            BeautifyRenderer.shadowSizeMin,
            min(BeautifyRenderer.shadowSizeMax, CGFloat(sender.doubleValue))
        )
        onShadowSizeChanged?(clamped)
    }

    @objc private func showMorePresets() {
        onMoreRequested?(moreButton)
    }

    private func updateSelection() {
        for swatch in swatchButtons {
            swatch.isSelected = (swatch.preset.id == currentPresetID)
        }
        moreButton.isActive = currentPresetID.map { selectedID in
            !presets.contains(where: { $0.id == selectedID })
        } ?? false
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 8, yRadius: 8)
        AdaptiveChrome.toolbarBackground.setFill()
        path.fill()
    }
}

final class BeautifyPresetPickerView: NSView {
    var selectedPresetID: String? {
        didSet { updateSelection() }
    }

    var onPresetSelected: ((BeautifyPreset) -> Void)?

    private let presets: [BeautifyPreset]
    private let screen: NSScreen
    private var swatchViews: [BeautifySwatchView] = []

    private static let gridColumns = 6
    private static let swatchDiameter: CGFloat = 32
    private static let columnGap: CGFloat = 18
    private static let rowGap: CGFloat = 12
    private static let horizontalPadding: CGFloat = 18
    private static let verticalPadding: CGFloat = 18
    private static let maxGridItems = 24

    static func preferredSize(itemCount: Int) -> NSSize {
        let visibleCount = min(max(itemCount, 1), maxGridItems)
        let rowCount = (visibleCount + gridColumns - 1) / gridColumns
        let height = verticalPadding * 2
            + CGFloat(rowCount) * swatchDiameter
            + CGFloat(max(rowCount - 1, 0)) * rowGap
        return NSSize(width: 318, height: height)
    }

    init(
        frame: NSRect,
        presets: [BeautifyPreset],
        screen: NSScreen,
        selectedPresetID: String?
    ) {
        self.presets = presets
        self.screen = screen
        self.selectedPresetID = selectedPresetID
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func setup() {
        wantsLayer = true

        let firstRowY = bounds.maxY - Self.verticalPadding - Self.swatchDiameter
        for (index, preset) in presets.prefix(Self.maxGridItems).enumerated() {
            let row = index / Self.gridColumns
            let column = index % Self.gridColumns
            let swatch = BeautifySwatchView(
                frame: NSRect(
                    x: Self.horizontalPadding
                        + CGFloat(column) * (Self.swatchDiameter + Self.columnGap),
                    y: firstRowY
                        - CGFloat(row) * (Self.swatchDiameter + Self.rowGap),
                    width: Self.swatchDiameter,
                    height: Self.swatchDiameter
                ),
                preset: preset,
                isSelected: preset.id == selectedPresetID
            )
            swatch.itemIndex = index
            if preset.isWallpaper {
                BeautifyRenderer.loadWallpaperImage(for: screen) { [weak swatch] image in
                    swatch?.wallpaperThumbnail = image
                }
            }
            let click = NSClickGestureRecognizer(target: self, action: #selector(swatchTapped(_:)))
            swatch.addGestureRecognizer(click)
            addSubview(swatch)
            swatchViews.append(swatch)
        }
    }

    @objc private func swatchTapped(_ gesture: NSGestureRecognizer) {
        guard let swatch = gesture.view as? BeautifySwatchView else { return }
        let index = swatch.itemIndex
        guard presets.indices.contains(index) else { return }
        let preset = presets[index]
        selectedPresetID = preset.id
        onPresetSelected?(preset)
    }

    private func updateSelection() {
        for swatch in swatchViews {
            swatch.isSelected = swatch.preset.id == selectedPresetID
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 1, dy: 1)
        let path = NSBezierPath(roundedRect: rect, xRadius: 14, yRadius: 14)
        AdaptiveChrome.popoverBackground.setFill()
        path.fill()

        AdaptiveChrome.border.setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

class BeautifySwatchView: NSView {
    let preset: BeautifyPreset
    var isSelected: Bool = false {
        didSet { needsDisplay = true }
    }

    var itemIndex: Int = 0
    var wallpaperThumbnail: NSImage? {
        didSet { needsDisplay = true }
    }

    init(frame: NSRect, preset: BeautifyPreset, isSelected: Bool) {
        self.preset = preset
        self.isSelected = isSelected
        super.init(frame: frame)
        toolTip = preset.displayName
        setAccessibilityLabel(preset.displayName)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func draw(_ dirtyRect: NSRect) {
        let inset: CGFloat = isSelected ? 1 : 2
        let circleRect = bounds.insetBy(dx: inset, dy: inset)
        let clipPath = NSBezierPath(ovalIn: circleRect)
        NSGraphicsContext.saveGraphicsState()
        clipPath.addClip()

        if preset.isTransparent {
            BeautifyRenderer.drawCheckerboard(in: circleRect, square: 4)
        } else if preset.isWallpaper, let wpImage = wallpaperThumbnail {
            wpImage.draw(in: circleRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        } else if preset.isWallpaper {
            // Fallback: draw a landscape-like icon
            NSColor(red: 0.4, green: 0.65, blue: 0.45, alpha: 1).setFill()
            circleRect.fill()
            let sky = NSRect(x: circleRect.origin.x, y: circleRect.midY,
                             width: circleRect.width, height: circleRect.height / 2)
            NSColor(red: 0.55, green: 0.75, blue: 0.92, alpha: 1).setFill()
            sky.fill()
        } else if let gradient = NSGradient(starting: preset.startColor, ending: preset.endColor) {
            gradient.draw(in: circleRect, angle: preset.angleDegrees)
        } else {
            preset.startColor.setFill()
            circleRect.fill()
        }
        NSGraphicsContext.restoreGraphicsState()

        // Subtle outer border keeps both light and dark presets visible
        let border = NSBezierPath(ovalIn: circleRect)
        AdaptiveChrome.border.setStroke()
        border.lineWidth = 0.5
        border.stroke()

        if isSelected {
            let ring = NSBezierPath(ovalIn: bounds)
            accentGreen.setStroke()
            ring.lineWidth = 2
            ring.stroke()
        }
    }
}

// MARK: - Selection Chrome Overlay

/// Sits above the editor's `canvasScrollView` (so the dashed border + handles
/// stay visible even when beautify expands the canvas frame with a gradient
/// background). Empty space falls through; only handle hits are claimed, and
/// they drive `SelectionView`'s external resize API so the rest of the editor
/// reuses the existing resize → relayout pipeline.

#endif
