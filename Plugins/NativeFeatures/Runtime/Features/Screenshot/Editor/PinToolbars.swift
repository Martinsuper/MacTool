#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 PinLauncher.swift 按类型拆分。
import AppKit

// MARK: - Pin Toolbar

final class PinToolbarView: NSView {
    static let preferredWidth: CGFloat = 202
    static let preferredHeight = FloatingControlChrome.height
    static let iconButtonSide: CGFloat = 24
    static let zoomMinimumWidth: CGFloat = 40

    private static let horizontalInset: CGFloat = 6
    private static let itemGap: CGFloat = 4

    var onEdit: (() -> Void)?
    var onOCR: (() -> Void)?
    var onCopy: (() -> Void)?
    var onDrag: ((NSEvent) -> Void)?
    var onResetZoom: (() -> Void)?
    var onClose: (() -> Void)?
    var onPointerEvent: (() -> Void)?
    var onScrollWheel: ((NSEvent) -> Void)?
    var onMagnify: ((NSEvent) -> Void)?
    var isOCRActive = false {
        didSet { ocrButton.isActive = isOCRActive }
    }

    var zoomScale: CGFloat = 1.0 {
        didSet {
            zoomLabel.setPercentage(Int(round(zoomScale * 100)))
        }
    }

    private let editButton = PinToolbarIconButton(
        symbolName: "pencil",
        accessibilityLabel: L10n.pinToolbarEdit,
        symbolPointSize: 14
    )
    private let ocrButton = PinToolbarIconButton(
        symbolName: "text.viewfinder",
        accessibilityLabel: L10n.tipOCR,
        symbolPointSize: 14
    )
    private let copyButton = PinToolbarIconButton(
        symbolName: "doc.on.doc",
        accessibilityLabel: L10n.pinToolbarCopy,
        symbolPointSize: 14
    )
    private let dragButton = PinToolbarDragButton(
        symbolName: "cursorarrow.motionlines",
        accessibilityLabel: L10n.pinToolbarDrag,
        symbolPointSize: 14
    )
    private let zoomLabel = PinToolbarZoomButton()
    private let closeButton = PinToolbarIconButton(
        symbolName: "xmark",
        accessibilityLabel: L10n.pinToolbarClose,
        style: .destructive,
        symbolPointSize: 14
    )
    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup() {
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.cornerCurve = .continuous
        layer?.cornerRadius = FloatingControlChrome.cornerRadius
        layer?.borderWidth = FloatingControlChrome.borderWidth
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.24
        layer?.shadowRadius = 5
        layer?.shadowOffset = NSSize(width: 0, height: -1)
        applyAppearance()

        editButton.toolTip = L10n.pinToolbarEdit
        editButton.target = self
        editButton.action = #selector(editTapped)
        ocrButton.toolTip = L10n.tipOCR
        ocrButton.target = self
        ocrButton.action = #selector(ocrTapped)
        copyButton.toolTip = L10n.pinToolbarCopy
        copyButton.target = self
        copyButton.action = #selector(copyTapped)
        dragButton.toolTip = L10n.pinToolbarDrag
        dragButton.onDrag = { [weak self] event in
            self?.onPointerEvent?()
            self?.onDrag?(event)
        }

        zoomLabel.onClick = { [weak self] in
            self?.onResetZoom?()
        }
        closeButton.toolTip = L10n.pinToolbarClose
        closeButton.target = self
        closeButton.action = #selector(closeTapped)

        zoomLabel.alignment = .center

        addSubview(closeButton)
        addSubview(dragButton)
        addSubview(editButton)
        addSubview(ocrButton)
        addSubview(copyButton)
        addSubview(zoomLabel)
    }

    override func layout() {
        super.layout()

        let optionalButtons = [dragButton, editButton, ocrButton, copyButton]
        var hiddenButtonCount = 0
        while hiddenButtonCount < optionalButtons.count,
              Self.requiredWidth(
                  optionalButtonCount: optionalButtons.count - hiddenButtonCount
              ) > bounds.width {
            hiddenButtonCount += 1
        }

        for (index, button) in optionalButtons.enumerated() {
            button.isHidden = index < hiddenButtonCount
        }

        let buttonSide = min(Self.iconButtonSide, max(0, bounds.height - 4))
        let buttonY = (bounds.height - buttonSide) / 2
        var x = Self.horizontalInset
        closeButton.frame = NSRect(
            x: x,
            y: buttonY,
            width: buttonSide,
            height: buttonSide
        )
        x += buttonSide + Self.itemGap

        for button in optionalButtons.dropFirst(hiddenButtonCount) {
            button.frame = NSRect(x: x, y: buttonY, width: buttonSide, height: buttonSide)
            x += buttonSide + Self.itemGap
        }
        zoomLabel.isHidden = false
        zoomLabel.frame = NSRect(
            x: x,
            y: max(0, buttonY + 4),
            width: max(0, bounds.width - Self.horizontalInset - x),
            height: max(0, buttonSide - 8)
        )
    }

    private static func requiredWidth(optionalButtonCount: Int) -> CGFloat {
        let iconCount = 1 + max(0, optionalButtonCount)
        let gapCount = iconCount
        return horizontalInset * 2
            + CGFloat(iconCount) * iconButtonSide
            + CGFloat(gapCount) * itemGap
            + zoomMinimumWidth
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        layer?.backgroundColor = AdaptiveChrome.resolvedCGColor(
            AdaptiveChrome.floatingBackground,
            for: effectiveAppearance
        )
        layer?.borderColor = AdaptiveChrome.resolvedCGColor(
            AdaptiveChrome.border,
            for: effectiveAppearance
        )
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func scrollWheel(with event: NSEvent) {
        onPointerEvent?()
        onScrollWheel?(event)
    }

    override func magnify(with event: NSEvent) {
        onPointerEvent?()
        onMagnify?(event)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onPointerEvent?()
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        onPointerEvent?()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onPointerEvent?()
    }

    override func mouseDown(with event: NSEvent) {
        onPointerEvent?()
    }

    override func mouseDragged(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {}

    @objc private func editTapped() {
        onEdit?()
    }

    @objc private func ocrTapped() {
        onOCR?()
    }

    @objc private func copyTapped() {
        onCopy?()
    }

    @objc private func closeTapped() {
        onClose?()
    }
}

final class PinToolbarZoomButton: NSButton {
    var onClick: (() -> Void)?

    init() {
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        focusRingType = .exterior
        setButtonType(.momentaryPushIn)
        target = self
        action = #selector(clicked)
        setPercentage(100)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    func setPercentage(_ percentage: Int) {
        let value = "\(percentage)%"
        attributedTitle = NSAttributedString(
            string: value,
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.labelColor
            ]
        )
        setAccessibilityLabel(value)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }

    override func magnify(with event: NSEvent) {
        nextResponder?.magnify(with: event)
    }

    @objc private func clicked() {
        onClick?()
    }
}

class PinToolbarIconButton: NSButton {
    enum Style {
        case standard
        case destructive
    }

    var isActive = false {
        didSet { updateAppearance() }
    }

    private let style: Style

    init(
        symbolName: String,
        accessibilityLabel: String,
        style: Style = .standard,
        symbolPointSize: CGFloat = 12
    ) {
        self.style = style
        super.init(frame: .zero)
        title = ""
        isBordered = false
        imagePosition = .imageOnly
        bezelStyle = .regularSquare
        focusRingType = .none
        wantsLayer = true
        layer?.masksToBounds = true
        setAccessibilityLabel(accessibilityLabel)

        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityLabel) {
            let config = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .semibold)
            self.image = image.withSymbolConfiguration(config)
        }
        updateAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { false }

    override func layout() {
        super.layout()
        layer?.cornerRadius = min(bounds.width, bounds.height) / 2
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }

    override func magnify(with event: NSEvent) {
        nextResponder?.magnify(with: event)
    }

    private func updateAppearance() {
        switch style {
        case .standard:
            contentTintColor = isActive ? .white : .labelColor
            layer?.backgroundColor = AdaptiveChrome.resolvedCGColor(
                isActive ? accentGreen.withAlphaComponent(0.86) : .clear,
                for: effectiveAppearance
            )
        case .destructive:
            contentTintColor = .systemRed
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }
}

final class PinToolbarDragButton: PinToolbarIconButton {
    var onDrag: ((NSEvent) -> Void)?
    private var mouseDownPoint: NSPoint?
    private var didStartDrag = false

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        didStartDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard !didStartDrag, let mouseDownPoint else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - mouseDownPoint.x, point.y - mouseDownPoint.y) > 3 else {
            return
        }
        didStartDrag = true
        onDrag?(event)
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownPoint = nil
        didStartDrag = false
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }
}

final class TextPinToolbarView: NSView {
    static let preferredWidth: CGFloat = 106
    static let preferredHeight: CGFloat = 34

    var onClose: (() -> Void)?
    var onEdit: (() -> Void)?
    var onEditText: (() -> Void)?
    var onPointerEvent: ((NSEvent) -> Void)?

    private let closeButton = PinToolbarIconButton(symbolName: "xmark", accessibilityLabel: L10n.imageMergeClose)
    private let textEditButton = PinToolbarIconButton(symbolName: "textformat", accessibilityLabel: L10n.pinToolbarEditText)
    private let editButton = PinToolbarIconButton(symbolName: "pencil", accessibilityLabel: L10n.pinToolbarEdit)
    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup() {
        wantsLayer = true
        layer?.masksToBounds = false

        closeButton.toolTip = L10n.imageMergeClose
        closeButton.target = self
        closeButton.action = #selector(closeTapped)
        textEditButton.toolTip = L10n.pinToolbarEditText
        textEditButton.target = self
        textEditButton.action = #selector(editTextTapped)
        editButton.toolTip = L10n.pinToolbarEdit
        editButton.target = self
        editButton.action = #selector(editTapped)

        addSubview(closeButton)
        addSubview(textEditButton)
        addSubview(editButton)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
            self.trackingArea = nil
        }

        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func layout() {
        super.layout()

        let buttonSide = min(28, max(22, bounds.height - 6))
        let buttonY = (bounds.height - buttonSide) / 2
        let horizontalInset: CGFloat = 4
        let gap = max(4, (bounds.width - horizontalInset * 2 - buttonSide * 3) / 2)

        closeButton.frame = NSRect(
            x: horizontalInset,
            y: buttonY,
            width: buttonSide,
            height: buttonSide
        )
        textEditButton.frame = NSRect(
            x: closeButton.frame.maxX + gap,
            y: buttonY,
            width: buttonSide,
            height: buttonSide
        )
        editButton.frame = NSRect(
            x: textEditButton.frame.maxX + gap,
            y: buttonY,
            width: buttonSide,
            height: buttonSide
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(
            roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
            xRadius: bounds.height / 2,
            yRadius: bounds.height / 2
        )
        AdaptiveChrome.toolbarBackground.setFill()
        path.fill()

        AdaptiveChrome.border.setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onPointerEvent?(event)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        onPointerEvent?(event)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onPointerEvent?(event)
    }

    override func mouseDown(with event: NSEvent) {
        onPointerEvent?(event)
    }

    override func mouseDragged(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {}

    @objc private func closeTapped() {
        onClose?()
    }

    @objc private func editTextTapped() {
        onEditText?()
    }

    @objc private func editTapped() {
        onEdit?()
    }
}

#endif
