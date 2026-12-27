#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 EditWindowController.swift 拆分（结构性拆分，消除单文件巨型类型堆叠）；
//  类型可见性由 file-private 放宽为 internal 以跨文件引用。
import AppKit
import Carbon
import QuartzCore
import UniformTypeIdentifiers

final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, keyEquivalent: String = "", handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: nil, keyEquivalent: keyEquivalent)
        target = self
        action = #selector(run)
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func run() {
        handler()
    }
}

final class EditorScrollView: NSScrollView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        horizontalScrollElasticity = .none
        verticalScrollElasticity = .none
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func scrollWheel(with event: NSEvent) {
        // Screen-backed annotations must stay aligned with the frozen desktop.
        // Only a taller, self-contained image (such as a scroll capture) pans.
        guard let canvas = editorCanvasView,
              canvas.hasPreviewImage || canvas.overrideBaseImage != nil,
              let documentView,
              documentView.frame.height > contentView.bounds.height + 0.5 else { return }
        super.scrollWheel(with: event)
    }

    weak var editorCanvasView: EditCanvasView?
    /// When `true`, every viewport click is captured (drawing tools, long
    /// screenshot preview, beautify chrome). When `false` the scroll view
    /// only forwards clicks claimed by the canvas (including empty space
    /// for marquee selection), leaving the surrounding viewport available
    /// to SelectionView and its resize handles.
    var isInteractionEnabled = false

    override func hitTest(_ point: NSPoint) -> NSView? {
        let result = super.hitTest(point)
        if isInteractionEnabled {
            return result
        }
        guard let canvas = editorCanvasView, let hit = result else { return nil }
        if hit === canvas || hit.isDescendant(of: canvas) {
            return hit
        }
        return nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func scrollToTop() {
        guard let documentView else { return }
        let topOffset = max(0, documentView.frame.height - contentView.bounds.height)
        contentView.scroll(to: NSPoint(x: 0, y: topOffset))
        reflectScrolledClipView(contentView)
    }
}

/// Shared button behavior for the main row, custom side bar and More grid.
class EditorToolbarView: NSView {
    enum Orientation { case horizontal, vertical, grid }

    /// Button run geometry. `preferredSize` derives the capsule size from
    /// these so the dark background always wraps the buttons exactly.
    static let buttonSize: CGFloat = 40
    static let symbolPointSize: CGFloat = 18
    static let buttonSpacing: CGFloat = 6
    /// Inset along the main axis at both ends of the run.
    static let endPadding: CGFloat = 15
    /// Inset on the cross axis — keeps a 52pt-thick capsule around 40pt buttons.
    static let crossPadding: CGFloat = 6

    let orientation: Orientation
    private let items: [ToolbarItemID]

    private static let gridHeight: CGFloat = 62
    private var compactGrid = false
    private let availableWidth: CGFloat
    private let showsMore: Bool
    private(set) var moreButton: ToolButton?
    var onMore: (() -> Void)?
    private var dividers: [CGFloat] = []

    private var columns: Int { max(1, min(8, Int((availableWidth - 20) / 80))) }
    private var cellWidth: CGFloat { min(88, floor((availableWidth - 20) / CGFloat(columns))) }
    // The ellipsis is a disclosure control, never a persisted tool or shortcut.
    private let slots: [ToolbarItemID?]
    private var gridSize: NSSize {
        let rows = (items.count + columns - 1) / columns
        return NSSize(width: CGFloat(columns) * cellWidth + 20, height: CGFloat(rows) * Self.gridHeight + 20)
    }

    private func hasDivider(before item: ToolbarItemID?) -> Bool {
        showsMore && [.rectangle, .undo, .pin, .close].contains(item)
    }

    private var step: CGFloat {
        let padding = 2 * Self.endPadding - Self.buttonSpacing
        let count = CGFloat(slots.count)
        let separators = CGFloat(slots.filter(hasDivider).count) * 10
        return min(Self.buttonSize + Self.buttonSpacing, (availableWidth - padding - separators) / max(1, count))
    }

    var preferredSize: NSSize {
        let thickness = Self.buttonSize + Self.crossPadding * 2
        let padding = 2 * Self.endPadding - Self.buttonSpacing
        switch orientation {
        case .grid where !compactGrid: return gridSize
        case .horizontal, .grid:
            let run = CGFloat(slots.count) * step + CGFloat(slots.filter(hasDivider).count) * 10 + padding
            return NSSize(width: max(run, thickness), height: thickness)
        case .vertical:
            let run = CGFloat(items.count) * (Self.buttonSize + Self.buttonSpacing) + padding
            return NSSize(width: thickness, height: max(run, thickness))
        }
    }

    var onItemTriggered: ((ToolbarItemID) -> Void)?
    /// Press-and-drag callbacks for the "move selection" handle. The first
    /// fires on mouseDown so the controller can capture the starting rect;
    /// the second fires on every drag with the cumulative window-space
    /// delta from the press; the third fires on mouseUp.
    var onMoveSelectionStart: (() -> Void)?
    var onMoveSelectionDrag: ((CGSize) -> Void)?
    var onMoveSelectionEnd: (() -> Void)?

    /// Every button keyed by its id — drives selection state, enable/disable,
    /// and frame lookups. `MoveSelectionDragHandle` values are not `ToolButton`s.
    private var buttons: [ToolbarItemID: NSView] = [:]
    init(items: [ToolbarItemID], orientation: Orientation, showsMore: Bool = false, availableWidth: CGFloat) {
        var slots: [ToolbarItemID?] = items
        if showsMore { slots.insert(nil, at: items.firstIndex(of: .pin) ?? items.count) }
        self.slots = slots
        self.showsMore = showsMore
        self.availableWidth = availableWidth
        self.items = items
        self.orientation = orientation
        super.init(frame: NSRect(origin: .zero, size: .zero))
        setFrameSize(preferredSize)
        setupButtons()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func updateSelection(tool: EditTool) {
        for (id, view) in buttons {
            guard id.kind == .toggleTool, let btn = view as? ToolButton else { continue }
            btn.isSelected = (id.editTool == tool)
        }
    }

    /// Sets the active highlight on a stateful button (scroll capture,
    /// beautify). No-op if this toolbar doesn't hold the item.
    func setActive(_ active: Bool, for id: ToolbarItemID) {
        (buttons[id] as? ToolButton)?.isSelected = active
    }

    /// Enables/disables a button and dims it when disabled.
    func setEnabled(_ enabled: Bool, for id: ToolbarItemID) {
        guard let btn = buttons[id] as? ToolButton else { return }
        btn.isEnabled = enabled
        btn.alphaValue = enabled ? 1.0 : 0.35
    }

    /// Replaces the item's icon with a 16pt progress indicator (or a static
    /// hourglass under Reduce Motion) while an import is running. The button
    /// stays in place but becomes unclickable; its accessibility label is not
    /// changed — only the dynamic value is.
    func setImporting(_ importing: Bool, for id: ToolbarItemID, reducedMotion: Bool) {
        guard let btn = buttons[id] as? ToolButton else { return }
        btn.setLoading(importing, reducedMotion: reducedMotion, idleTip: id.tooltip)
        btn.isEnabled = !importing
        btn.alphaValue = importing ? 0.65 : 1.0
    }

    /// `true` if this toolbar holds the given item.
    func contains(_ id: ToolbarItemID) -> Bool { buttons[id] != nil }

    /// Frame of an item's button in this toolbar's coordinate space.
    func frame(for id: ToolbarItemID) -> NSRect? { buttons[id]?.frame }

    // Convenience wrappers so callers don't repeat the id literals.
    func setScrollCaptureActive(_ active: Bool) { setActive(active, for: .scrollCapture) }
    func setScrollCaptureEnabled(_ enabled: Bool) { setEnabled(enabled, for: .scrollCapture) }
    func setBeautifyActive(_ active: Bool) { setActive(active, for: .beautify) }
    func setUndoEnabled(_ enabled: Bool) { setEnabled(enabled, for: .undo) }
    func setRedoEnabled(_ enabled: Bool) { setEnabled(enabled, for: .redo) }
    func setRecordingEnabled(_ enabled: Bool) {
        setEnabled(enabled, for: .record)
    }

    /// For a nearly full-height capture, use the same buttons in a single
    /// icon row. Keeping the instances preserves enabled/selected state.
    func fitGrid(availableHeight: CGFloat) {
        let compact = availableHeight < gridSize.height && availableWidth >= CGFloat(items.count) * 32 + 24
        guard orientation == .grid, compactGrid != compact else { return }
        compactGrid = compact
        setFrameSize(preferredSize)
        let stride = step
        for (index, id) in items.enumerated() {
            buttons[id]?.frame = gridFrame(index: index, stride: stride)
            (buttons[id] as? ToolButton)?.caption = compact ? nil : id.localizedTitle
        }
    }

    private func gridFrame(index: Int, stride: CGFloat) -> NSRect {
        if compactGrid {
            return NSRect(x: Self.endPadding + CGFloat(index) * stride, y: Self.crossPadding,
                          width: min(Self.buttonSize, stride), height: Self.buttonSize)
        }
        return NSRect(x: 10 + CGFloat(index % columns) * cellWidth,
                      y: bounds.height - 10 - CGFloat(index / columns + 1) * Self.gridHeight,
                      width: cellWidth, height: Self.gridHeight)
    }

    private func setupButtons() {
        let size = Self.buttonSize
        let stride = step
        var x = Self.endPadding
        var index = 0
        for (slot, id) in slots.enumerated() {
            let frame: NSRect
            switch orientation {
            case .horizontal:
                if hasDivider(before: id) {
                    dividers.append(x + 2)
                    x += 10
                }
                frame = NSRect(x: x, y: Self.crossPadding, width: min(size, stride), height: size)
                x += stride
            case .vertical:
                let y = bounds.height - Self.endPadding - size - CGFloat(slot) * (size + Self.buttonSpacing)
                frame = NSRect(x: Self.crossPadding, y: y, width: size, height: size)
            case .grid:
                frame = gridFrame(index: slot, stride: stride)
            }
            guard let id else {
                let button = ToolButton(frame: frame, symbolName: "ellipsis", normalColor: .labelColor,
                                        selectedColor: accentGreen, symbolPointSize: Self.symbolPointSize)
                button.hoverTip = L10n.s("tipMoreTools")
                button.setAccessibilityLabel(button.hoverTip)
                button.setAccessibilityIdentifier("capcap.toolbar.more")
                button.target = self
                button.action = #selector(moreTapped)
                moreButton = button
                addSubview(button)
                continue
            }
            let view = makeButton(for: id, index: index, frame: frame)
            index += 1
            if orientation == .grid { (view as? ToolButton)?.caption = id.localizedTitle }
            buttons[id] = view
            addSubview(view)
        }
    }

    @objc private func moreTapped() { onMore?() }

    private func makeButton(for id: ToolbarItemID, index: Int, frame: NSRect) -> NSView {
        // The move-selection handle is a press-drag gesture, not a tap target.
        if id.kind == .dragHandle {
            let handle = MoveSelectionDragHandle(frame: frame)
            handle.hoverTip = id.tooltip
            handle.onDragStart = { [weak self] in self?.onMoveSelectionStart?() }
            handle.onDrag = { [weak self] delta in self?.onMoveSelectionDrag?(delta) }
            handle.onDragEnd = { [weak self] in self?.onMoveSelectionEnd?() }
            return handle
        }

        let btn = ToolButton(
            frame: frame,
            symbolName: id.symbolName,
            normalColor: id.normalColor,
            selectedColor: id.selectedColor,
            symbolPointSize: Self.symbolPointSize,
            iconImage: id.iconImage(pointSize: Self.symbolPointSize)
        )
        btn.hoverTip = id.tooltip
        btn.setAccessibilityLabel(id.tooltip)
        btn.setAccessibilityIdentifier("capcap.toolbar.\(id.rawValue)")
        btn.target = self
        btn.action = #selector(buttonTapped(_:))
        btn.tag = index
        // Upload is unavailable until an upload provider is configured.
        if id == .upload {
            let hasProvider = SCDefaults.hasUsableUploadProvider
            btn.isEnabled = hasProvider
            btn.alphaValue = hasProvider ? 1.0 : 0.35
        }
        return btn
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 8, yRadius: 8)
        AdaptiveChrome.toolbarBackground.setFill()
        path.fill()
        NSColor.separatorColor.setFill()
        for x in dividers {
            NSRect(x: x, y: bounds.midY - 11, width: 1, height: 22).fill()
        }
    }

    @objc private func buttonTapped(_ sender: ToolButton) {
        guard sender.tag >= 0, sender.tag < items.count else { return }
        let id = items[sender.tag]
        guard id != .moveSelection else { return }
        onItemTriggered?(id)
    }
}

// MARK: - Tool Button

class ToolButton: NSButton {
    var caption: String? {
        didSet {
            needsDisplay = true
            loadingIndicator?.setFrameOrigin(NSPoint(x: bounds.midX - 8, y: bounds.midY - 8 + iconOffset))
        }
    }

    var isSelected = false {
        didSet { needsDisplay = true }
    }

    /// Text shown by the dark hover tooltip. nil = no tip.
    var hoverTip: String?

    private var iconOffset: CGFloat { caption == nil ? 0 : (isFlipped ? -10 : 10) }
    private let normalColor: NSColor
    private let selectedColor: NSColor
    private var hoverTrackingArea: NSTrackingArea?
    private var loadingIndicator: NSView?
    private var idleHoverTip: String?

    init(frame: NSRect, symbolName: String, normalColor: NSColor, selectedColor: NSColor, symbolPointSize: CGFloat = 14, iconImage: NSImage? = nil) {
        self.normalColor = normalColor
        self.selectedColor = selectedColor
        super.init(frame: frame)

        bezelStyle = .regularSquare
        isBordered = false
        setButtonType(.momentaryPushIn)

        if let iconImage {
            image = iconImage
        } else if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .medium)
            // Keep the text tool's Aa glyph independent of the system language.
            let localizedImage = symbolName == "textformat" ? img.withLocale(Locale(identifier: "en")) : img
            image = localizedImage.withSymbolConfiguration(config)
        }

        contentTintColor = normalColor
        wantsLayer = true
    }

    /// Replaces the icon with a 16pt spinner, or a static hourglass when the
    /// user has Reduce Motion enabled. Accessibility label stays "Insert
    /// Image"; only the dynamic value announces the in-progress state.
    func setLoading(_ loading: Bool, reducedMotion: Bool, idleTip: String?) {
        idleHoverTip = idleTip
        if loading {
            if loadingIndicator == nil {
                let indicator: NSView
                if reducedMotion {
                    let symbol = NSImage(systemSymbolName: "hourglass", accessibilityDescription: nil) ?? NSImage()
                    let imageView = NSImageView(image: symbol)
                    imageView.imageScaling = NSImageScaling.scaleProportionallyUpOrDown
                    imageView.contentTintColor = NSColor.controlAccentColor
                    indicator = imageView
                } else {
                    let spinner = NSProgressIndicator(frame: .zero)
                    spinner.style = .spinning
                    spinner.controlSize = .small
                    spinner.isIndeterminate = true
                    spinner.startAnimation(nil)
                    indicator = spinner
                }
                indicator.frame = NSRect(
                    x: (bounds.width - 16) / 2,
                    y: (bounds.height - 16) / 2 + iconOffset,
                    width: 16,
                    height: 16
                )
                indicator.setAccessibilityElement(false)
                addSubview(indicator)
                loadingIndicator = indicator
            }
            hoverTip = L10n.imageImportInProgressShort
            setAccessibilityValue(L10n.imageImportInProgressShort)
        } else {
            loadingIndicator?.removeFromSuperview()
            loadingIndicator = nil
            hoverTip = idleHoverTip
            setAccessibilityValue(nil)
        }
        needsDisplay = true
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
        if isSelected {
            contentTintColor = selectedColor
            let bgPath = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 6, yRadius: 6)
            AdaptiveChrome.selectedFill.setFill()
            bgPath.fill()
        } else {
            contentTintColor = normalColor
        }
        // NSButtonCell lays out SF Symbols using their text alignment rect,
        // which excludes some ascenders/descenders. Its rendering can clip
        // those parts on a different backing scale. Draw the full symbol in
        // points and let NSImage rasterize for the current graphics context.
        let color = isSelected ? selectedColor : normalColor
        if let caption {
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            style.lineBreakMode = .byTruncatingTail
            let rect = NSRect(x: 3, y: isFlipped ? bounds.height - 23 : 6, width: bounds.width - 6, height: 17)
            caption.draw(in: rect, withAttributes: [
                .paragraphStyle: style, .font: NSFont.systemFont(ofSize: 12), .foregroundColor: color
            ])
        }
        guard let image, loadingIndicator == nil else { return }
        let tinted = NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            color.setFill()
            rect.fill(using: .sourceAtop)
            return true
        }
        let imageRect = NSRect(
            x: bounds.midX - image.size.width / 2,
            y: bounds.midY - image.size.height / 2 + iconOffset,
            width: image.size.width,
            height: image.size.height
        )
        tinted.draw(in: imageRect, from: .zero, operation: .sourceOver,
                    fraction: !isEnabled ? 0.5 : (isHighlighted ? 0.65 : 1),
                    respectFlipped: true, hints: nil)
    }
}

// MARK: - Move-selection Drag Handle

/// Toolbar button that lets the user drag the entire selection rect by
/// pressing-and-holding it. Visually mirrors `ToolButton` so it sits in the
/// row consistently, but it acts as a drag handle rather than a tap target
/// — `mouseDown` starts a drag, `mouseDragged` reports cumulative deltas in
/// window coordinates, and `mouseUp` finalizes.

#endif
