#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 EditWindowController.swift 拆分（结构性拆分，消除单文件巨型类型堆叠）；
//  类型可见性由 file-private 放宽为 internal 以跨文件引用。
import AppKit
import Carbon
import QuartzCore
import UniformTypeIdentifiers


// MARK: - Emoji Sub-toolbar

final class EmojiSubToolbar: NSView {
    static let preferredVisibleWidth: CGFloat = horizontalPad * 2
        + moreButtonSize
        + moreButtonGap
        + CGFloat(visibleEmojiCount) * itemSize
        + CGFloat(visibleEmojiCount - 1) * itemGap
    static let minimumVisibleWidth: CGFloat = preferredVisibleWidth

    var emojis: [String] {
        didSet { rebuildEmojiViews() }
    }

    var selectedEmoji: String? {
        didSet { updateSelection() }
    }

    var onEmojiSelected: ((String) -> Void)?
    var onMoreRequested: ((NSView) -> Void)?

    private let moreButton = MoreOptionsButton(
        frame: .zero,
        toolTip: L10n.tipMoreEmoji
    )
    private var emojiViews: [EmojiChoiceView] = []

    private static let visibleEmojiCount = 10
    private static let itemSize: CGFloat = 30
    private static let itemGap: CGFloat = 4
    private static let horizontalPad: CGFloat = 8
    private static let moreButtonSize: CGFloat = 30
    private static let moreButtonGap: CGFloat = 8

    init(frame: NSRect, emojis: [String], selectedEmoji: String?) {
        self.emojis = emojis
        self.selectedEmoji = selectedEmoji
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func setup() {
        moreButton.target = self
        moreButton.action = #selector(showMoreEmojiPicker)
        addSubview(moreButton)

        rebuildEmojiViews()
    }

    override func layout() {
        super.layout()

        let centerY = bounds.midY
        var x = Self.horizontalPad
        for view in emojiViews {
            view.frame = NSRect(
                x: x,
                y: centerY - Self.itemSize / 2,
                width: Self.itemSize,
                height: Self.itemSize
            )
            x += Self.itemSize + Self.itemGap
        }

        moreButton.frame = NSRect(
            x: bounds.maxX - Self.horizontalPad - Self.moreButtonSize,
            y: centerY - Self.moreButtonSize / 2,
            width: Self.moreButtonSize,
            height: Self.moreButtonSize
        )
    }

    private func rebuildEmojiViews() {
        for view in emojiViews {
            view.removeFromSuperview()
        }
        emojiViews.removeAll()

        for emoji in emojis.prefix(Self.visibleEmojiCount) {
            let item = EmojiChoiceView(
                frame: .zero,
                emoji: emoji,
                isSelected: emoji == selectedEmoji,
                fontSize: 19
            )
            item.onSelect = { [weak self] emoji in
                self?.onEmojiSelected?(emoji)
            }
            addSubview(item)
            emojiViews.append(item)
        }

        needsLayout = true
    }

    private func updateSelection() {
        for view in emojiViews {
            view.isSelected = view.emoji == selectedEmoji
        }
    }

    @objc private func showMoreEmojiPicker() {
        onMoreRequested?(moreButton)
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 8, yRadius: 8)
        AdaptiveChrome.toolbarBackground.setFill()
        path.fill()
    }
}

final class EmojiPickerView: NSView {
    static let preferredSize = NSSize(width: 520, height: 226)

    var selectedEmoji: String? {
        didSet { updateSelection() }
    }

    var onEmojiSelected: ((String) -> Void)?

    private let emojis: [String]
    private var choiceViews: [EmojiChoiceView] = []

    private static let gridColumns = 8
    private static let gridItemSize: CGFloat = 32
    private static let gridColumnGap: CGFloat = 25
    private static let gridRowGap: CGFloat = 8
    private static let topPad: CGFloat = 16
    private static let maxGridItems = 40

    init(frame: NSRect, emojis: [String], selectedEmoji: String?) {
        self.emojis = emojis
        self.selectedEmoji = selectedEmoji
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func setup() {
        wantsLayer = true

        let gridWidth = CGFloat(Self.gridColumns) * Self.gridItemSize
            + CGFloat(Self.gridColumns - 1) * Self.gridColumnGap
        let gridLeft = (bounds.width - gridWidth) / 2
        let gridTopY = bounds.maxY - Self.topPad - Self.gridItemSize

        for (index, emoji) in emojis.prefix(Self.maxGridItems).enumerated() {
            let row = index / Self.gridColumns
            let column = index % Self.gridColumns
            addChoice(
                emoji: emoji,
                frame: NSRect(
                    x: gridLeft + CGFloat(column) * (Self.gridItemSize + Self.gridColumnGap),
                    y: gridTopY - CGFloat(row) * (Self.gridItemSize + Self.gridRowGap),
                    width: Self.gridItemSize,
                    height: Self.gridItemSize
                ),
                fontSize: 23
            )
        }
    }

    private func addChoice(emoji: String, frame: NSRect, fontSize: CGFloat) {
        let item = EmojiChoiceView(
            frame: frame,
            emoji: emoji,
            isSelected: emoji == selectedEmoji,
            fontSize: fontSize
        )
        item.onSelect = { [weak self] emoji in
            self?.onEmojiSelected?(emoji)
        }
        addSubview(item)
        choiceViews.append(item)
    }

    private func updateSelection() {
        for view in choiceViews {
            view.isSelected = view.emoji == selectedEmoji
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

final class EmojiChoiceView: NSView {
    let emoji: String
    var onSelect: ((String) -> Void)?
    var isSelected: Bool {
        didSet { needsDisplay = true }
    }

    private let fontSize: CGFloat
    private var hoverTrackingArea: NSTrackingArea?
    private var isHovering = false {
        didSet { needsDisplay = true }
    }

    init(frame: NSRect, emoji: String, isSelected: Bool, fontSize: CGFloat) {
        self.emoji = emoji
        self.isSelected = isSelected
        self.fontSize = fontSize
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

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
        isHovering = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
    }

    override func mouseDown(with event: NSEvent) {
        onSelect?(emoji)
    }

    override func draw(_ dirtyRect: NSRect) {
        if isSelected || isHovering {
            let bg = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: 7, yRadius: 7)
            (isSelected ? AdaptiveChrome.selectedFill : AdaptiveChrome.subtleFill).setFill()
            bg.fill()
            if isSelected {
                accentGreen.setStroke()
                bg.lineWidth = 1.4
                bg.stroke()
            }
        }

        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize)
        ]
        let size = (emoji as NSString).size(withAttributes: attributes)
        let point = NSPoint(
            x: bounds.midX - size.width / 2,
            y: bounds.midY - size.height / 2
        )
        (emoji as NSString).draw(at: point, withAttributes: attributes)
    }
}

final class MoreOptionsButton: NSButton {
    var isActive = false {
        didSet { needsDisplay = true }
    }

    private var hoverTrackingArea: NSTrackingArea?
    private var isHovering = false {
        didSet { needsDisplay = true }
    }

    init(frame frameRect: NSRect, toolTip: String) {
        super.init(frame: frameRect)
        configure(toolTip: toolTip)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configure(toolTip: String) {
        bezelStyle = .regularSquare
        isBordered = false
        setButtonType(.momentaryPushIn)
        imagePosition = .imageOnly
        self.toolTip = toolTip
        setAccessibilityLabel(toolTip)
        contentTintColor = .secondaryLabelColor
        wantsLayer = true
        (cell as? NSButtonCell)?.highlightsBy = []

        if let image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: toolTip) {
            self.image = image.withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: 17, weight: .medium)
            )
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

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
        isHovering = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
    }

    override func draw(_ dirtyRect: NSRect) {
        let emphasized = isHovering || isHighlighted || isActive
        contentTintColor = isActive ? accentGreen : (emphasized ? .labelColor : .secondaryLabelColor)
        if emphasized {
            let bg = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: 7, yRadius: 7)
            (isActive ? AdaptiveChrome.selectedFill : AdaptiveChrome.subtleFill).setFill()
            bg.fill()
            if isActive {
                accentGreen.setStroke()
                bg.lineWidth = 1.2
                bg.stroke()
            }
        }
        super.draw(dirtyRect)
    }
}

#endif
