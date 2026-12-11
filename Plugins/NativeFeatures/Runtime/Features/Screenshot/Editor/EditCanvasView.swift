#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
// Classic screenshot module restored from v1.0.6. Structural split done:
// undo/redo, mouse, drawing, selection-handle and interaction method groups
// live in EditCanvasView+*.swift extensions; this file keeps the class core.
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
import AppKit

enum EditTool {
    case none
    case pen
    case marker
    case spotlight
    case mosaic
    case eraser
    case magnifier
    case rectangle
    case ellipse
    case arrow
    case line
    case numbered
    case text
    case emoji
    case scrollCapture
}

class EditCanvasView: NSView {
    static let fallbackShapePreviewSeed: UInt64 = 0xC0DEC0DEC0DEC0DE

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        EditorImageImportWarmup.warm()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        EditorImageImportWarmup.warm()
    }

    var captureRect: CGRect?
    var captureScreen: NSScreen?
    var preSnapshot: CGImage?
    weak var hostSelectionView: SelectionView?
    /// When set (image-edit mode), this image is the source-of-truth base
    /// instead of preSnapshot/live capture.
    var overrideBaseImage: NSImage?
    /// Exact clicked-window image, including the WindowServer alpha mask.
    var windowBaseImage: NSImage?
    var activeTool: EditTool = .none {
        didSet {
            if oldValue == .text, activeTool != .text {
                activeTextField?.commit()
            }
            if oldValue == .eraser, activeTool != .eraser {
                if eraserSelection?.didDelete != true {
                    discardPendingUndo()
                }
                eraserSelection = nil
            }
            if activeTool != .none, marqueeSelection != nil {
                marqueeSelection = nil
                needsDisplay = true
            }
            if activeTool == .eraser {
                selectedIndex = nil
            }
            if activeTool != .emoji {
                emojiPreviewPoint = nil
            }
            if activeTool != .marker {
                updateMarkerPreview(at: nil)
            }
            if activeTool != .rectangle && activeTool != .ellipse {
                shapeRoughSeed = nil
            }
            // Tool change can affect what counts as "interactive area" — refresh
            // cursor immediately under the current mouse position.
            refreshCursorAtCurrentLocation()
        }
    }

    var previewImage: NSImage?
    var imageRotation: ImageRotation = .none
    var presentationScale: CGFloat = 1
    /// Changes only when the document coordinate space is rebuilt (a new base
    /// image). Async insertions captured before that point are discarded.
    var geometryVersion = UUID()
    var onImageRotationChanged: (() -> Void)?

    var orientedDisplaySize: NSSize {
        imageRotation.orientedSize(NSSize(
            width: bounds.width * presentationScale,
            height: bounds.height * presentationScale
        ))
    }

    /// Keep logical coordinates stable as a rotated image is fitted on screen.
    /// AppKit applies this frame transform to subviews and event conversion too.
    func setPresentationScale(_ scale: CGFloat) {
        let logicalSize = bounds.size
        presentationScale = scale
        frameRotation = 0
        setFrameSize(NSSize(width: logicalSize.width * scale, height: logicalSize.height * scale))
        setBoundsSize(logicalSize)
        frameRotation = imageRotation.degrees
    }

    func rotateImage(clockwise: Bool) {
        commitActiveTextEditing()
        cancelInFlightInteraction()
        discardPotentialConfirmDoubleClick()
        recordUndo()
        imageRotation = imageRotation.turned(clockwise: clockwise)
        onImageRotationChanged?()
        needsDisplay = true
        refreshCursorAtCurrentLocation()
    }

    /// When non-nil, `draw(_:)` clips its drawing to a rounded rect of this
    /// radius. Used by the beautify flow so the canvas content shows with
    /// rounded corners matching the container's frame.
    var beautifyCornerRadius: CGFloat?
    let beautifyCornerMask = BeautifyRenderer.CornerMask()

    /// Fallback base image used during live drawing when `previewImage` is
    /// nil. The beautify flow sets this to a snapshot of the current screen
    /// area so the user sees the actual content under the gradient frame
    /// (without it, normal screenshots show only gradient because the editor
    /// overlay is transparent over the desktop passthrough).
    var externalBaseImage: NSImage?
    /// Normal editing sits above the frozen desktop snapshot. Give images
    /// with an alpha channel an opaque, preview-only surface so their
    /// translucent pixels are composited exactly once instead of revealing
    /// the original window (and its shadow) underneath. Beautify disables
    /// this because its container supplies the intended preview background.
    var drawsTransparencyBackdrop = true {
        didSet {
            if oldValue != drawsTransparencyBackdrop {
                needsDisplay = true
            }
        }
    }

    // Current drawing properties (set by toolbar)
    var currentColor: NSColor = EditorStyleDefaults.primaryColor {
        didSet { activeTextField?.annotationColor = currentColor }
    }

    /// Whether new text annotations get a contrast outline.
    var currentTextStroke: Bool = SCDefaults.lastTextStroke {
        didSet { activeTextField?.hasStroke = currentTextStroke }
    }

    /// Whether new text annotations render as callout bubbles with an arrow handle.
    var currentTextCallout: Bool = SCDefaults.lastTextCallout {
        didSet { activeTextField?.hasCallout = currentTextCallout }
    }

    /// Fill mode for newly drawn rectangles/ellipses.
    var currentShapeFillMode: ShapeFillMode = SCDefaults.lastShapeFillMode
    /// Border style for newly drawn rectangles/ellipses.
    var currentShapeStrokeStyle: ShapeStrokeStyle = SCDefaults.lastShapeStrokeStyle
    var currentLineWidth: CGFloat = EditorStyleDefaults.standardLineWidth
    var currentNumberSize: CGFloat = EditorStyleDefaults.numberSize
    var currentArrowStyle: ArrowStyle = SCDefaults.lastArrowStyle
    /// Base width for the marker brush. Drawn at `× MarkerAnnotation.brushScale`.
    /// The hover indicator mirrors the resulting brush height, so a width
    /// change from the sub-toolbar has to redraw it immediately.
    var currentMarkerLineWidth: CGFloat = EditorStyleDefaults.markerLineWidth {
        didSet {
            guard currentMarkerLineWidth != oldValue else { return }
            invalidateMarkerPreview(at: markerPreviewPoint, forLineWidth: oldValue)
            invalidateMarkerPreview(at: markerPreviewPoint, forLineWidth: currentMarkerLineWidth)
        }
    }

    /// Marker uses a separate color slot so switching tools keeps the
    /// highlighter's yellow without overriding the pen's red, and vice-versa.
    var currentMarkerColor: NSColor = EditorStyleDefaults.markerColor
    var currentMosaicBlockSize: CGFloat = CGFloat(SCDefaults.mosaicBlockSize)
    var currentMosaicStyle: MosaicStyle = SCDefaults.mosaicStyle
    var currentMosaicBlurRadius: CGFloat = CGFloat(SCDefaults.mosaicBlurRadius)
    var currentFontSize: CGFloat = CGFloat(SCDefaults.lastTextFontSize) {
        didSet {
            guard let field = activeTextField else { return }
            field.font = TextAnnotation.font(named: currentFontName, size: currentFontSize)
            field.sizeToFitText()
        }
    }

    /// Font family for new text annotations. nil = the system bold default.
    var currentFontName: String? = SCDefaults.textFontName {
        didSet {
            guard currentFontName != oldValue, let field = activeTextField else { return }
            field.annotationFontName = currentFontName
            field.font = TextAnnotation.font(named: currentFontName, size: currentFontSize)
            field.sizeToFitText()
        }
    }

    var currentEmoji: String? {
        didSet {
            if activeTool == .emoji {
                needsDisplay = true
            }
        }
    }

    // Annotations stack (supports undo)
    var annotations: [Annotation] = [] {
        didSet { setAccessibilityValue("\(annotations.count)") }
    }

    // In-progress drawing state — pen and marker collect raw mouse points
    // and rebuild a smoothed bezier on every change so the live preview
    // matches the committed annotation.
    var currentPenPoints: [NSPoint]?
    var currentMarkerPoints: [NSPoint]?
    var shapeStart: NSPoint?
    var shapeCurrent: NSPoint?
    var shapeRoughSeed: UInt64?
    /// Base image snapshot captured when a magnifier drag begins, reused for
    /// both the live preview and the committed lens so the (possibly
    /// expensive) base-image lookup happens only once per drag.
    var magnifierBaseImage: NSImage?
    var numberCounter: Int = 1
    var activeTextField: EditableTextField?
    /// When editing an existing text annotation, we remove it from the
    /// `annotations` array so it isn't drawn under the editor and stash the
    /// original here. On commit it's discarded; on cancel/Esc it's reinserted
    /// at its original index.
    var editingOriginalAnnotation: TextAnnotation?
    var editingOriginalIndex: Int?
    /// Active drag interaction on a committed annotation. Captured in
    /// `mouseDown` regardless of which tool is active — clicking on any
    /// existing draggable annotation always starts a drag, so the user can
    /// reposition marks without first deselecting their tool.
    var dragState: DragState?
    /// Pending number creation. `start` is the click point (badge center);
    /// `current` follows the drag, becoming the arrow tip on commit. When
    /// the cursor never moves, tip stays at start so the badge commits
    /// without an arrow.
    var pendingNumberCreate: PendingNumberCreate?
    /// Pending text creation — same idea as number, plus a `wasEditing` flag
    /// so a click that just committed an in-progress field doesn't pop a new
    /// one.
    var pendingTextCreate: PendingTextCreate?
    var emojiPreviewPoint: NSPoint?
    /// Hover position of the highlighter footprint indicator. Screen-only: it
    /// is painted in `draw(_:)` and never by `drawCommittedAnnotations`, so it
    /// cannot leak into an exported or copied image.
    var markerPreviewPoint: NSPoint?
    var hoveredAnnotationIndex: Int?
    /// Active eraser drag rectangle. Matching annotations are removed as
    /// soon as they intersect the rectangle.
    var eraserSelection: EraserSelection?
    /// Screen-only selection gesture on empty canvas while no tool is active
    var marqueeSelection: MarqueeSelection?
    let dragThreshold: CGFloat = 4
    /// Primary selected annotation. Existing single-selection paths read this
    /// value for sub-toolbar seeding and handle editing, while `selectedIndexes`
    /// carries the full multi-selection set.
    var selectedIndex: Int? {
        get { primarySelectedIndex }
        set {
            if let newValue {
                setSelectedIndexes([newValue], primary: newValue)
            } else {
                setSelectedIndexes([], primary: nil)
            }
        }
    }

    var selectedIndexes: Set<Int> = []
    var primarySelectedIndex: Int?
    var validSelectedIndexes: [Int] {
        selectedIndexes.filter { annotations.indices.contains($0) }.sorted()
    }

    /// Fired when the selected annotation identity changes — non-nil when a
    /// selection is gained, nil when the selection clears. Used by the
    /// controller to switch the active tool / sub-toolbar to match the
    /// selected annotation and seed it with that annotation's properties.
    var onAnnotationSelected: ((Annotation?) -> Void)?
    /// Fired when selection enters or leaves multi-select mode. The editor
    /// controller uses this to hide sub-toolbars and clear active tools only
    /// for true multi-selection, without disrupting normal drawing flows.
    var onMultiSelectionChanged: ((Bool) -> Void)?
    /// Fired whenever undo / redo availability changes so toolbar buttons can
    /// reflect the real history state instead of acting as no-op controls.
    var onHistoryStateChanged: ((Bool, Bool) -> Void)?
    /// Fired after the emoji tool stamps a sticker so the controller can clear
    /// the pending emoji without leaving the tool.
    var onEmojiStamped: (() -> Void)?

    func notifySelectionChanged() {
        guard let cb = onAnnotationSelected else { return }
        // A live marquee can temporarily cross just one annotation. Delay
        // its property toolbar until mouse-up so it cannot activate a tool
        // and interrupt the selection gesture.
        if marqueeSelection == nil,
           selectedIndexes.count == 1, let idx = selectedIndex, idx < annotations.count {
            cb(annotations[idx])
        } else {
            cb(nil)
        }
    }

    func setSelectedIndexes(_ indexes: Set<Int>, primary: Int? = nil) {
        let wasMultiSelecting = selectedIndexes.count > 1
        let validIndexes = Set(indexes.filter { annotations.indices.contains($0) })
        let resolvedPrimary: Int?
        if let primary, validIndexes.contains(primary) {
            resolvedPrimary = primary
        } else if let current = primarySelectedIndex, validIndexes.contains(current) {
            resolvedPrimary = current
        } else {
            resolvedPrimary = validIndexes.max()
        }

        let changed = validIndexes != selectedIndexes || resolvedPrimary != primarySelectedIndex
        selectedIndexes = validIndexes
        primarySelectedIndex = resolvedPrimary
        if changed {
            needsDisplay = true
            let isMultiSelecting = validIndexes.count > 1
            if wasMultiSelecting != isMultiSelecting {
                onMultiSelectionChanged?(isMultiSelecting)
            }
            notifySelectionChanged()
        }
    }

    func toggleSelection(of index: Int) {
        var next = selectedIndexes
        if next.contains(index) {
            next.remove(index)
            setSelectedIndexes(next)
        } else {
            next.insert(index)
            setSelectedIndexes(next, primary: index)
        }
    }

    /// The currently selected annotation, if any. Read by the controller
    /// when seeding sub-toolbar values.
    var selectedAnnotation: Annotation? {
        guard selectedIndexes.count == 1, let idx = selectedIndex, idx < annotations.count else { return nil }
        return annotations[idx]
    }

    @discardableResult
    func clearMultiSelection() -> Bool {
        guard selectedIndexes.count > 1 else { return false }
        selectedIndex = nil
        return true
    }

    var handleDragState: HandleDragState?

    struct DragState {
        let index: Int
        let startMouse: NSPoint
        let originals: [Int: Annotation]
        var didDrag: Bool
    }

    func annotationForBodyDrag(_ annotation: Annotation, by delta: NSPoint) -> Annotation {
        if let magnifier = annotation as? MagnifierAnnotation {
            return magnifier.translatedPreservingSourceFocus(by: delta)
        }
        if let text = annotation as? TextAnnotation {
            return text.translatedBodyPreservingCalloutTip(by: delta)
        }
        if let mosaic = annotation as? MosaicAnnotation {
            return translatedMosaic(mosaic, by: delta)
        }
        return annotation.translated(by: delta)
    }

    /// Move a mosaic by reapplying its effect to the image at the new frame
    /// position. The mosaic is an edited region of the screenshot, not a
    /// movable texture, so the frame itself decides what gets pixelated.
    func translatedMosaic(_ mosaic: MosaicAnnotation, by delta: NSPoint) -> Annotation {
        let newRect = mosaic.rect.offsetBy(dx: delta.x, dy: delta.y)
        guard
            let baseImage = resolveBaseImageForEditing(),
            let region = MosaicTool.createMosaicRegion(
                rect: newRect,
                imageSize: bounds.size,
                baseImage: baseImage,
                blockSize: mosaic.blockSize,
                style: mosaic.style,
                blurRadius: mosaic.blurRadius
            )
        else {
            return mosaic.translated(by: delta)
        }
        return MosaicAnnotation(
            rect: region.rect,
            pixelatedImage: region.pixelatedImage,
            blockSize: mosaic.blockSize,
            style: mosaic.style,
            blurRadius: mosaic.blurRadius
        )
    }

    struct PendingTextCreate {
        let start: NSPoint
        var current: NSPoint
        let wasEditing: Bool
    }

    struct PendingNumberCreate {
        let start: NSPoint
        var current: NSPoint
    }

    struct EraserSelection {
        let start: NSPoint
        var current: NSPoint
        var didDelete: Bool
    }

    struct MarqueeSelection {
        let start: NSPoint
        var current: NSPoint
        let initialIndexes: Set<Int>
        var didDrag = false
    }

    /// One of the eight resize grips around a resizable annotation — four
    /// corners plus four edge midpoints. Coordinates are y-up (canvas
    /// space), so "top" maps to `maxY`.
    enum ResizeAnchor: CaseIterable {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left

        var movesMinX: Bool { self == .topLeft || self == .left || self == .bottomLeft }
        var movesMaxX: Bool { self == .topRight || self == .right || self == .bottomRight }
        var movesMinY: Bool { self == .bottomLeft || self == .bottom || self == .bottomRight }
        var movesMaxY: Bool { self == .topLeft || self == .top || self == .topRight }

        /// Center of this grip for a given rect, in canvas coordinates.
        func point(in rect: NSRect) -> NSPoint {
            let x: CGFloat = movesMinX ? rect.minX : (movesMaxX ? rect.maxX : rect.midX)
            let y: CGFloat = movesMinY ? rect.minY : (movesMaxY ? rect.maxY : rect.midY)
            return NSPoint(x: x, y: y)
        }
    }

    enum ResizeConstraint {
        case none
        case preserveAspectRatio
        case square
    }

    /// Active drag on a selection handle (rotate / curve / number tip /
    /// magnifier source / resize). The original annotation is captured so
    /// escape-style cancellations (e.g. tool switch mid-drag) can restore it
    /// cleanly.
    enum HandleDragKind {
        case rotate, curve, tip, textCalloutTip, secondTextCalloutTip
        case magnifierSource, arrowStart, arrowEnd
        case resize(ResizeAnchor)
    }

    struct HandleDragState {
        let kind: HandleDragKind
        let index: Int
        let original: Annotation
        let startMouse: NSPoint
        /// For rotate: the angle from annotation center to startMouse,
        /// captured at mouseDown so the rotation delta is anchored.
        let startAngle: CGFloat
        /// For rotate: the original rotation captured at mouseDown.
        let startRotation: CGFloat
    }

    static let rotateHandleSize: CGFloat = 22
    static let rotateHandleOffset: CGFloat = 22
    static let curveHandleSize: CGFloat = 14
    static let tipHandleSize: CGFloat = 14
    static let textCalloutHandleSize: CGFloat = 13
    static let magnifierSourceHandleSize: CGFloat = 14
    static let endpointHandleSize: CGFloat = 12
    static let resizeHandleSize: CGFloat = 10
    static let actionButtonSize: CGFloat = 22
    /// Small +/- stepper buttons shown under a selected numbered badge.
    static let numberStepButtonSize: CGFloat = 20
    static let selectionBoxPad: CGFloat = 6
    static let hoverBoxPad: CGFloat = 5
    static let hoverColor = NSColor(calibratedRed: 0.0, green: 0.56, blue: 1.0, alpha: 1.0)
    static let selectionOutlineColor = NSColor(calibratedWhite: 0.36, alpha: 0.9)

    var trackingArea: NSTrackingArea?

    var hasPreviewImage: Bool { previewImage != nil }

    // Use normal NSView hit testing even with no active tool: empty canvas
    // starts a marquee. The selection chrome above us still owns crop grips.
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Re-enter inline edit mode for an existing text annotation by removing
    /// the original from the canvas and creating a fresh editable text field
    /// at the same position with the same text pre-filled. On commit the new
    /// content replaces it; on cancel the original is reinserted.
    ///
    /// **Deferred to the next runloop tick on purpose.** Calling
    /// `makeFirstResponder` from inside a mouseDown stack frame can cause
    /// AppKit to immediately resign the new field once the surrounding
    /// mouse-event dispatch finishes — `controlTextDidEndEditing` then fires
    /// and our commit handler tears the field back down before the user
    /// sees it. Posting async lets the click finish dispatching first; the
    /// field is then created against a quiescent run loop and stays put.
    func reEditTextAnnotation(at index: Int, annotation: TextAnnotation) {
        // The source annotation is briefly removed from the array while the
        // editor is open, so any stale selection on it would point at the
        // wrong row. Drop it before starting the edit.
        selectedIndex = nil
        DispatchQueue.main.async { [weak self] in
            self?.beginTextEditing(
                bottomLeft: annotation.origin,
                fontSize: annotation.fontSize,
                fontName: annotation.fontName,
                color: annotation.color,
                hasStroke: annotation.hasStroke,
                hasCallout: annotation.hasCallout,
                calloutTip: annotation.calloutTip,
                secondCalloutTip: annotation.secondCalloutTip,
                initialText: annotation.text,
                rotation: annotation.rotation,
                replacingIndex: index
            )
        }
    }

    // MARK: - Split-relocated state（自扩展迁回主类：扩展不得含存储属性）

    var undoStack: [EditorSnapshot] = []
    var redoStack: [EditorSnapshot] = []
    /// State immediately before the first click in a possible double-click.
    ///
    /// Drawing tools handle a single click eagerly: pen/marker can add a dot,
    /// numbered/emoji can add an item, and text can open an editor. If the
    /// second click confirms the screenshot, restore this state first so that
    /// the double-click gesture itself never changes the copied image.
    var confirmDoubleClickBaseline: RestorableState?
    /// Stash for drag-style operations and text edits — captured before the
    /// mutation begins, then either committed (drag actually moved / text
    /// edit produced a change) or discarded (just a click / cancel).
    var pendingSnapshot: EditorSnapshot?
    static var annotationPasteboard: [Annotation] = []
    static let defaultPasteOffset = NSPoint(x: 12, y: -12)
    /// True between `beginSelectionAdjustment()` and `commitSelectionAdjustment()`
    /// once a live mutate has actually changed the annotation. Used to
    /// suppress no-op undo entries when the user clicks the slider but
    /// doesn't drag.
    var selectionAdjustmentDirty: Bool = false
}

#endif
