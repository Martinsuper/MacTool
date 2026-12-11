#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 EditWindowController.swift 拆分（结构性拆分，消除单文件巨型类型堆叠）；
//  类型可见性由 file-private 放宽为 internal 以跨文件引用。
import AppKit
import Carbon
import QuartzCore
import UniformTypeIdentifiers


// MARK: - Mosaic Sub-toolbar

class MosaicSubToolbar: NSView {
    private var currentStyle: MosaicStyle
    private var currentBlockSize: CGFloat
    private var currentBlurRadius: CGFloat
    var onAdjustmentBegan: (() -> Void)?
    var onSettingsChanged: ((MosaicStyle, CGFloat, CGFloat) -> Void)?
    var onAdjustmentEnded: (() -> Void)?

    private var slider: HUDSlider!
    private var styleButtons: [ToolButton] = []

    static let preferredWidth: CGFloat = 252
    private static let leadingPad: CGFloat = 12
    private static let buttonSize: CGFloat = 28
    private static let sliderWidth: CGFloat = 154

    init(frame: NSRect, style: MosaicStyle, blockSize: CGFloat, blurRadius: CGFloat) {
        self.currentStyle = style
        self.currentBlockSize = blockSize
        self.currentBlurRadius = blurRadius
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func setup() {
        var x = Self.leadingPad
        let midY = bounds.midY

        for (index, style) in [MosaicStyle.pixelate, .blur].enumerated() {
            let tip = style == .pixelate ? L10n.tipMosaic : L10n.mosaicBlur
            let blurIcon: NSImage? = style == .blur ? NSImage(size: NSSize(width: 20, height: 20), flipped: false) { rect in
                NSGradient(
                    starting: NSColor.black,
                    ending: NSColor.black.withAlphaComponent(0)
                )?.draw(in: NSBezierPath(ovalIn: rect), relativeCenterPosition: .zero)
                return true
            } : nil
            let button = ToolButton(
                frame: NSRect(x: x, y: midY - Self.buttonSize / 2,
                              width: Self.buttonSize, height: Self.buttonSize),
                symbolName: "square.grid.3x3.fill",
                normalColor: .secondaryLabelColor,
                selectedColor: accentGreen,
                iconImage: blurIcon
            )
            button.tag = index
            button.hoverTip = tip
            button.setAccessibilityLabel(tip)
            button.target = self
            button.action = #selector(styleChanged(_:))
            addSubview(button)
            styleButtons.append(button)
            x += Self.buttonSize
        }

        x += 8
        let separator = NSView(frame: NSRect(x: x, y: midY - 9, width: 1, height: 18))
        separator.wantsLayer = true
        separator.layer?.backgroundColor = AdaptiveChrome.separator.cgColor
        addSubview(separator)
        x += 10

        let s = HUDSlider(
            value: Double(currentBlockSize),
            minValue: SCDefaults.mosaicBlockSizeMin,
            maxValue: SCDefaults.mosaicBlockSizeMax,
            target: self,
            action: #selector(sliderChanged(_:))
        )
        s.isContinuous = true
        s.frame = NSRect(
            x: x,
            y: midY - HUDSlider.preferredHeight / 2,
            width: Self.sliderWidth,
            height: HUDSlider.preferredHeight
        )
        s.onEditingBegan = { [weak self] in self?.onAdjustmentBegan?() }
        s.onEditingEnded = { [weak self] in self?.onAdjustmentEnded?() }
        addSubview(s)
        slider = s
        updateControls()
    }

    @objc private func styleChanged(_ sender: ToolButton) {
        let style: MosaicStyle = sender.tag == 0 ? .pixelate : .blur
        guard style != currentStyle else { return }
        onAdjustmentBegan?()
        currentStyle = style
        updateControls()
        onSettingsChanged?(currentStyle, currentBlockSize, currentBlurRadius)
        onAdjustmentEnded?()
    }

    private func updateControls() {
        let isBlur = currentStyle == .blur
        for (index, button) in styleButtons.enumerated() {
            button.isSelected = (index == 1) == isBlur
            button.setAccessibilityValue(button.isSelected ? 1 : 0)
        }
        slider.minValue = isBlur ? SCDefaults.mosaicBlurRadiusMin : SCDefaults.mosaicBlockSizeMin
        slider.maxValue = isBlur ? SCDefaults.mosaicBlurRadiusMax : SCDefaults.mosaicBlockSizeMax
        slider.doubleValue = Double(isBlur ? currentBlurRadius : currentBlockSize)
        let tip = isBlur ? L10n.mosaicBlurAmount : L10n.mosaicGranularity
        slider.toolTip = tip
        slider.setAccessibilityLabel(tip)
    }

    @objc private func sliderChanged(_ sender: HUDSlider) {
        let value = CGFloat(min(max(sender.doubleValue, sender.minValue), sender.maxValue))
        if currentStyle == .blur {
            currentBlurRadius = value
        } else {
            currentBlockSize = value
        }
        onSettingsChanged?(currentStyle, currentBlockSize, currentBlurRadius)
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 8, yRadius: 8)
        AdaptiveChrome.toolbarBackground.setFill()
        path.fill()
    }
}

// MARK: - Text Sub-toolbar

/// Text-tool sub-toolbar — color swatches plus a 10–100 font-size slider.
class TextSubToolbar: NSView {
    var currentColor: NSColor = .red
    var currentFontSize: CGFloat = CGFloat(SCDefaults.lastTextFontSize)
    var currentFontName: String? = SCDefaults.textFontName
    var strokeEnabled: Bool = false
    var calloutEnabled: Bool = false
    var onColorChanged: ((NSColor) -> Void)?
    /// Fired when the user grabs the slider thumb (mouseDown phase).
    var onFontSizeBegan: (() -> Void)?
    /// Fired on every slider tick during a drag.
    var onFontSizeChanged: ((CGFloat) -> Void)?
    /// Fired when the user releases the slider (mouseUp phase).
    var onFontSizeEnded: (() -> Void)?
    /// Fired when the outline checkbox is toggled.
    var onStrokeChanged: ((Bool) -> Void)?
    /// Fired when the callout checkbox is toggled.
    var onCalloutChanged: ((Bool) -> Void)?
    /// Fired when a font family is picked. nil = the system default.
    var onFontNameChanged: ((String?) -> Void)?
    /// Fired after the font menu is dismissed so the editor can take focus back.
    var onFontMenuClosed: (() -> Void)?

    private var colorButtons: [NSView] = []
    private var fontButton: HUDPopupButton!
    private var slider: HUDSlider!
    private var strokeCheckbox: HUDCheckboxButton!
    private var calloutCheckbox: HUDCheckboxButton!

    private let dynamicColor: NSColor?
    private let baseColors: [NSColor] = EditorStyleDefaults.paletteColors
    private var colors: [NSColor] {
        guard let dynamicColor else { return baseColors }
        return baseColors + [dynamicColor]
    }

    // Layout metrics, shared between `setup()` and `preferredWidth` so the
    // view is always wide enough for everything it lays out.
    private static let leadingPad: CGFloat = 12
    private static let fontButtonWidth: CGFloat = 116
    private static let fontButtonHeight: CGFloat = 22
    /// Gap between a control and the separator that follows it, mirroring the
    /// `slider -> separator` spacing already used further down the row.
    private static let sectionGap: CGFloat = 8
    /// Gap between a separator and the control that follows it.
    private static let postSeparatorGap: CGFloat = 9
    private static let sliderWidth: CGFloat = 150
    private static let swatchSize: CGFloat = 18
    private static let swatchGap: CGFloat = 5
    private static let separatorGap: CGFloat = 6
    private static let checkboxGap: CGFloat = 8
    private static let trailingPad: CGFloat = 12
    private static var baseColorCount: CGFloat { CGFloat(EditorStyleDefaults.paletteColors.count) }

    /// Left edge of the font-size slider — the font picker sits before it.
    private static var sliderStartX: CGFloat {
        leadingPad + fontButtonWidth + sectionGap + 1 + postSeparatorGap
    }

    /// Right edge of the last color swatch — the swatch row's extent.
    private static func swatchRowEnd(hasDynamicColor: Bool) -> CGFloat {
        let colorCount = baseColorCount + (hasDynamicColor ? 1.0 : 0.0)
        return sliderStartX + sliderWidth + 8 + 1 + 9
            + colorCount * swatchSize + max(colorCount - 1, 0) * swatchGap
    }

    private static func checkboxWidth(title: String) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let textWidth = ceil((title as NSString).size(withAttributes: [.font: font]).width)
        return 16 + 8 + textWidth
    }

    private static var strokeCheckboxWidth: CGFloat {
        checkboxWidth(title: L10n.textStrokeEffect)
    }

    private static var calloutCheckboxWidth: CGFloat {
        checkboxWidth(title: L10n.textCalloutEffect)
    }

    static func preferredWidth(dynamicColor: NSColor?) -> CGFloat {
        swatchRowEnd(hasDynamicColor: dynamicColor != nil)
            + separatorGap + 1 + checkboxGap
            + strokeCheckboxWidth + checkboxGap + calloutCheckboxWidth
            + trailingPad
    }

    init(
        frame: NSRect,
        currentColor: NSColor,
        currentFontSize: CGFloat,
        currentFontName: String?,
        dynamicColor: NSColor? = nil,
        strokeEnabled: Bool,
        calloutEnabled: Bool
    ) {
        self.currentColor = currentColor
        self.currentFontSize = currentFontSize
        self.currentFontName = currentFontName
        self.dynamicColor = dynamicColor
        self.strokeEnabled = strokeEnabled
        self.calloutEnabled = calloutEnabled
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func setup() {
        var x: CGFloat = TextSubToolbar.leadingPad
        let midY = bounds.midY

        // Font family picker. Fixed width with a truncating title so a long
        // family name can never push the rest of the row out of the HUD.
        let fontPicker = HUDPopupButton(
            frame: NSRect(
                x: x,
                y: midY - TextSubToolbar.fontButtonHeight / 2,
                width: TextSubToolbar.fontButtonWidth,
                height: TextSubToolbar.fontButtonHeight
            ),
            target: self,
            action: #selector(fontButtonClicked(_:))
        )
        fontPicker.titleText = FontCatalog.title(for: currentFontName)
        fontPicker.setAccessibilityLabel(L10n.textFontLabel)
        addSubview(fontPicker)
        fontButton = fontPicker
        x += TextSubToolbar.fontButtonWidth + TextSubToolbar.sectionGap

        // Vertical separator between the font picker and the size slider.
        let fontSep = AdaptiveSeparatorView(frame: NSRect(x: x, y: 6, width: 1, height: bounds.height - 12))
        addSubview(fontSep)
        x += 1 + TextSubToolbar.postSeparatorGap

        // Font-size slider.
        let s = HUDSlider(
            value: Double(currentFontSize),
            minValue: SCDefaults.textFontSizeMin,
            maxValue: SCDefaults.textFontSizeMax,
            target: self,
            action: #selector(sliderChanged(_:))
        )
        s.isContinuous = true
        s.frame = NSRect(
            x: x,
            y: midY - HUDSlider.preferredHeight / 2,
            width: TextSubToolbar.sliderWidth,
            height: HUDSlider.preferredHeight
        )
        s.onEditingBegan = { [weak self] in self?.onFontSizeBegan?() }
        s.onEditingEnded = { [weak self] in self?.onFontSizeEnded?() }
        addSubview(s)
        slider = s
        x += TextSubToolbar.sliderWidth + 8

        // Vertical separator between size controls and color swatches.
        let sep = AdaptiveSeparatorView(frame: NSRect(x: x, y: 6, width: 1, height: bounds.height - 12))
        addSubview(sep)
        x += 1 + 9

        // Color swatches. The dynamic picked color uses an ink-bottle glyph
        // rather than another static-looking palette dot.
        let swatchSize: CGFloat = TextSubToolbar.swatchSize
        for (i, color) in colors.enumerated() {
            let style: ColorSwatchView.Style = (dynamicColor != nil && i == baseColors.count)
                ? .pickedInkBottle
                : .paletteDot
            let swatch = ColorSwatchView(
                frame: NSRect(x: x, y: midY - swatchSize / 2, width: swatchSize, height: swatchSize),
                color: color,
                isSelected: colorsMatch(color, currentColor),
                style: style
            )
            if style == .pickedInkBottle {
                swatch.hoverTip = L10n.tipPickedInkBottle
            }
            swatch.itemIndex = i
            let click = NSClickGestureRecognizer(target: self, action: #selector(colorTapped(_:)))
            swatch.addGestureRecognizer(click)
            addSubview(swatch)
            colorButtons.append(swatch)
            x += swatchSize + TextSubToolbar.swatchGap
        }

        // Vertical separator between color swatches and the outline checkbox.
        let lastSwatchRightEdge = x - TextSubToolbar.swatchGap
        let strokeSepX = lastSwatchRightEdge + TextSubToolbar.separatorGap
        let strokeSep = AdaptiveSeparatorView(frame: NSRect(x: strokeSepX, y: 6, width: 1, height: bounds.height - 12))
        addSubview(strokeSep)

        // Outline checkbox.
        let checkboxHeight: CGFloat = 20
        let checkbox = HUDCheckboxButton(
            frame: NSRect(
                x: strokeSepX + 1 + TextSubToolbar.checkboxGap,
                y: midY - checkboxHeight / 2,
                width: TextSubToolbar.strokeCheckboxWidth,
                height: checkboxHeight
            ),
            title: L10n.textStrokeEffect,
            target: self,
            action: #selector(strokeCheckboxChanged(_:))
        )
        checkbox.state = strokeEnabled ? .on : .off
        addSubview(checkbox)
        strokeCheckbox = checkbox

        let calloutX = checkbox.frame.maxX + TextSubToolbar.checkboxGap
        let calloutCheckbox = HUDCheckboxButton(
            frame: NSRect(
                x: calloutX,
                y: midY - checkboxHeight / 2,
                width: TextSubToolbar.calloutCheckboxWidth,
                height: checkboxHeight
            ),
            title: L10n.textCalloutEffect,
            target: self,
            action: #selector(calloutCheckboxChanged(_:))
        )
        calloutCheckbox.state = calloutEnabled ? .on : .off
        addSubview(calloutCheckbox)
        self.calloutCheckbox = calloutCheckbox
    }

    @objc private func fontButtonClicked(_ sender: HUDPopupButton) {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let systemItem = ClosureMenuItem(title: L10n.textFontSystemDefault) { [weak self] in
            self?.selectFontName(nil)
        }
        systemItem.state = currentFontName == nil ? .on : .off
        menu.addItem(systemItem)
        menu.addItem(.separator())

        for family in FontCatalog.families {
            let item = ClosureMenuItem(title: FontCatalog.displayName(for: family)) { [weak self] in
                self?.selectFontName(family)
            }
            item.attributedTitle = FontCatalog.previewTitle(for: family)
            item.state = family == currentFontName ? .on : .off
            menu.addItem(item)
        }

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: sender)
        onFontMenuClosed?()
    }

    private func selectFontName(_ fontName: String?) {
        currentFontName = fontName
        fontButton?.titleText = FontCatalog.title(for: fontName)
        onFontNameChanged?(fontName)
    }

    @objc private func strokeCheckboxChanged(_ sender: HUDCheckboxButton) {
        strokeEnabled = sender.state == .on
        onStrokeChanged?(strokeEnabled)
    }

    @objc private func calloutCheckboxChanged(_ sender: HUDCheckboxButton) {
        calloutEnabled = sender.state == .on
        onCalloutChanged?(calloutEnabled)
    }

    @objc private func sliderChanged(_ sender: HUDSlider) {
        let raw = CGFloat(sender.doubleValue)
        let clamped = max(CGFloat(SCDefaults.textFontSizeMin), min(CGFloat(SCDefaults.textFontSizeMax), raw))

        currentFontSize = clamped
        onFontSizeChanged?(clamped)
    }

    @objc private func colorTapped(_ gesture: NSGestureRecognizer) {
        guard let view = gesture.view as? ColorSwatchView else { return }
        let index = view.itemIndex
        let paletteColors = colors
        guard index < paletteColors.count else { return }
        currentColor = paletteColors[index]
        onColorChanged?(currentColor)
        for (i, v) in colorButtons.enumerated() where i < paletteColors.count {
            (v as? ColorSwatchView)?.isSelected = colorsMatch(paletteColors[i], currentColor)
        }
    }

    private func colorsMatch(_ a: NSColor, _ b: NSColor) -> Bool {
        guard let ac = a.usingColorSpace(.deviceRGB), let bc = b.usingColorSpace(.deviceRGB) else { return false }
        return abs(ac.redComponent - bc.redComponent) < 0.01 &&
               abs(ac.greenComponent - bc.greenComponent) < 0.01 &&
               abs(ac.blueComponent - bc.blueComponent) < 0.01
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 8, yRadius: 8)
        AdaptiveChrome.toolbarBackground.setFill()
        path.fill()
    }
}

/// Shared hover behaviour for the custom-drawn style choices.
class StyleOptionView: NSView {
    var hoverTip: String? {
        didSet { setAccessibilityLabel(hoverTip) }
    }

    private var hoverTrackingArea: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = hoverTrackingArea { removeTrackingArea(area) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard let hoverTip, let window else { return }
        let frameOnScreen = window.convertToScreen(convert(bounds, to: nil))
        ToolTipWindow.show(text: hoverTip, anchor: frameOnScreen)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        ToolTipWindow.hide()
    }

    override func mouseDown(with event: NSEvent) {
        ToolTipWindow.hide()
        super.mouseDown(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { ToolTipWindow.hide() }
    }
}

final class ArrowStyleButtonView: StyleOptionView {
    let style: ArrowStyle
    var isSelected: Bool {
        didSet { needsDisplay = true }
    }

    init(frame: NSRect, style: ArrowStyle, isSelected: Bool) {
        self.style = style
        self.isSelected = isSelected
        super.init(frame: frame)
        switch style {
        case .tapered: hoverTip = L10n.arrowStyleTapered
        case .doubleEnded: hoverTip = L10n.arrowStyleDoubleEnded
        case .line: hoverTip = L10n.arrowStyleLine
        case .dotTail: hoverTip = L10n.arrowStyleDotTail
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let color = isSelected ? accentGreen : NSColor.secondaryLabelColor
        color.setFill()
        color.setStroke()

        let start = NSPoint(x: bounds.minX + 3, y: bounds.midY)
        let end = NSPoint(x: bounds.maxX - 3, y: bounds.midY)

        switch style {
        case .tapered:
            let path = NSBezierPath()
            let headLength: CGFloat = 8
            let headHalf: CGFloat = 4.5
            let neckHalf: CGFloat = 2.3
            let tailHalf: CGFloat = 1.1
            let baseX = end.x - headLength
            let neckX = end.x - headLength * 0.7
            path.move(to: end)
            path.line(to: NSPoint(x: baseX, y: end.y + headHalf))
            path.line(to: NSPoint(x: neckX, y: end.y + neckHalf))
            path.line(to: NSPoint(x: start.x, y: start.y + tailHalf))
            path.line(to: NSPoint(x: start.x, y: start.y - tailHalf))
            path.line(to: NSPoint(x: neckX, y: end.y - neckHalf))
            path.line(to: NSPoint(x: baseX, y: end.y - headHalf))
            path.close()
            path.fill()

        case .doubleEnded:
            let headLength: CGFloat = 7.5
            let shaft = NSBezierPath()
            shaft.move(to: NSPoint(x: start.x + headLength, y: start.y))
            shaft.line(to: NSPoint(x: end.x - headLength, y: end.y))
            shaft.lineWidth = 2
            shaft.lineCapStyle = .round
            shaft.stroke()
            drawRoundedHead(tip: end, unitX: 1, length: headLength, width: 6)
            drawRoundedHead(tip: start, unitX: -1, length: headLength, width: 6)

        case .line:
            let headLength: CGFloat = 7.5
            let shaft = NSBezierPath()
            shaft.move(to: start)
            shaft.line(to: NSPoint(x: end.x - headLength, y: end.y))
            shaft.lineWidth = 2
            shaft.lineCapStyle = .round
            shaft.stroke()
            drawRoundedHead(tip: end, unitX: 1, length: headLength, width: 6)

        case .dotTail:
            let radius: CGFloat = 3.4
            let headLength: CGFloat = 7.5
            let shaft = NSBezierPath()
            shaft.move(to: start)
            shaft.line(to: NSPoint(x: end.x - headLength, y: end.y))
            shaft.lineWidth = 2
            shaft.lineCapStyle = .round
            shaft.stroke()
            NSBezierPath(ovalIn: NSRect(
                x: start.x - radius,
                y: start.y - radius,
                width: radius * 2,
                height: radius * 2
            )).fill()
            drawRoundedHead(tip: end, unitX: 1, length: headLength, width: 6)
        }
    }

    private func drawRoundedHead(tip: NSPoint, unitX: CGFloat, length: CGFloat, width: CGFloat) {
        let head = arrowHead(tip: tip, unitX: unitX, length: length, width: width)
        head.lineJoinStyle = .round
        head.lineWidth = 0.9
        head.fill()
        head.stroke()
    }

    private func arrowHead(tip: NSPoint, unitX: CGFloat, length: CGFloat, width: CGFloat) -> NSBezierPath {
        let path = NSBezierPath()
        let baseX = tip.x - unitX * length
        path.move(to: tip)
        path.line(to: NSPoint(x: baseX, y: tip.y + width / 2))
        path.line(to: NSPoint(x: baseX, y: tip.y - width / 2))
        path.close()
        return path
    }
}

// MARK: - Color Swatch View

class ColorSwatchView: NSView {
    enum Style {
        case paletteDot
        case pickedInkBottle
    }

    let color: NSColor
    private let style: Style
    var hoverTip: String?
    var isSelected: Bool = false {
        didSet { needsDisplay = true }
    }

    var itemIndex: Int = 0
    private var hoverTrackingArea: NSTrackingArea?

    init(frame: NSRect, color: NSColor, isSelected: Bool, style: Style = .paletteDot) {
        self.color = color
        self.isSelected = isSelected
        self.style = style
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = hoverTrackingArea {
            removeTrackingArea(area)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard let tip = hoverTip, let window else { return }
        let frameInWindow = convert(bounds, to: nil)
        let frameOnScreen = window.convertToScreen(frameInWindow)
        ToolTipWindow.show(text: tip, anchor: frameOnScreen)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        ToolTipWindow.hide()
    }

    override func mouseDown(with event: NSEvent) {
        ToolTipWindow.hide()
        super.mouseDown(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { ToolTipWindow.hide() }
    }

    override func draw(_ dirtyRect: NSRect) {
        if style == .pickedInkBottle {
            drawInkBottle()
            return
        }

        // Draw color circle
        let inset: CGFloat = isSelected ? 1 : 2
        let path = NSBezierPath(ovalIn: bounds.insetBy(dx: inset, dy: inset))
        color.setFill()
        path.fill()

        if isSelected {
            // Draw green selection ring
            let ring = NSBezierPath(ovalIn: bounds)
            accentGreen.setStroke()
            ring.lineWidth = 2
            ring.stroke()
        }

        // Draw border for white/light colors
        if color == .white || color == NSColor(white: 0.5, alpha: 1.0) {
            let border = NSBezierPath(ovalIn: bounds.insetBy(dx: 2, dy: 2))
            NSColor.gray.withAlphaComponent(0.3).setStroke()
            border.lineWidth = 0.5
            border.stroke()
        }
    }

    private func drawInkBottle() {
        let unit = min(bounds.width, bounds.height) / 18.0
        let origin = NSPoint(
            x: bounds.midX - 9.0 * unit,
            y: bounds.midY - 9.0 * unit
        )

        func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> NSRect {
            NSRect(
                x: origin.x + x * unit,
                y: origin.y + y * unit,
                width: width * unit,
                height: height * unit
            )
        }

        if isSelected {
            let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.75, dy: 0.75))
            accentGreen.setStroke()
            ring.lineWidth = 2
            ring.stroke()
        }

        let bodyRect = rect(4.5, 4.0, 9.0, 9.8)
        let bodyPath = NSBezierPath(
            roundedRect: bodyRect,
            xRadius: 2.2 * unit,
            yRadius: 2.2 * unit
        )

        AdaptiveChrome.subtleFill.setFill()
        bodyPath.fill()

        let inkPath = NSBezierPath()
        let inset = 0.75 * unit
        let inkBottom = bodyRect.minY + inset
        let inkLeft = bodyRect.minX + inset
        let inkRight = bodyRect.maxX - inset
        let inkTop = bodyRect.minY + bodyRect.height * 0.58
        inkPath.move(to: NSPoint(x: inkLeft, y: inkBottom))
        inkPath.line(to: NSPoint(x: inkLeft, y: inkTop))
        inkPath.curve(
            to: NSPoint(x: inkRight, y: inkTop - 0.2 * unit),
            controlPoint1: NSPoint(x: bodyRect.minX + bodyRect.width * 0.36, y: inkTop + 1.15 * unit),
            controlPoint2: NSPoint(x: bodyRect.minX + bodyRect.width * 0.62, y: inkTop - 1.05 * unit)
        )
        inkPath.line(to: NSPoint(x: inkRight, y: inkBottom))
        inkPath.close()

        NSGraphicsContext.current?.saveGraphicsState()
        bodyPath.addClip()
        color.setFill()
        inkPath.fill()
        NSGraphicsContext.current?.restoreGraphicsState()

        let neckRect = rect(7.0, 12.7, 4.0, 2.0)
        let neckPath = NSBezierPath(roundedRect: neckRect, xRadius: 0.7 * unit, yRadius: 0.7 * unit)
        NSColor.secondaryLabelColor.setFill()
        neckPath.fill()

        let capRect = rect(6.2, 14.2, 5.6, 1.8)
        let capPath = NSBezierPath(roundedRect: capRect, xRadius: 0.8 * unit, yRadius: 0.8 * unit)
        NSColor.labelColor.setFill()
        capPath.fill()

        let highlight = NSBezierPath()
        highlight.move(to: NSPoint(x: bodyRect.minX + 2.5 * unit, y: bodyRect.minY + 2.1 * unit))
        highlight.line(to: NSPoint(x: bodyRect.minX + 2.5 * unit, y: bodyRect.maxY - 2.3 * unit))
        NSColor.quaternaryLabelColor.setStroke()
        highlight.lineWidth = 1
        highlight.lineCapStyle = .round
        highlight.stroke()

        NSColor.secondaryLabelColor.setStroke()
        bodyPath.lineWidth = 1
        bodyPath.stroke()

        AdaptiveChrome.border.setStroke()
        capPath.lineWidth = 0.6
        capPath.stroke()
    }
}

#endif
