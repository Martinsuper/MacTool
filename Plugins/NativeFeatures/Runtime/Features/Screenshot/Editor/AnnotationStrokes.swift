#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 Annotations.swift 按类型拆分。
import AppKit

enum ArrowStyle: String, CaseIterable {
    case tapered
    case doubleEnded
    case line
    case dotTail
}

enum NumberArrowShape {
    static let shaftWidth: CGFloat = 3
    static let headStrokeWidth: CGFloat = 1.5
    static let dotTailRadius: CGFloat = 5

    static var headLength: CGFloat { max(10, shaftWidth * 4) }
    static var headWidth: CGFloat { max(7, shaftWidth * 3) }

    static func headPath(
        tip: NSPoint,
        unitX: CGFloat,
        unitY: CGFloat,
        length: CGFloat = headLength,
        width: CGFloat = headWidth
    ) -> CGMutablePath {
        let baseX = tip.x - unitX * length
        let baseY = tip.y - unitY * length
        let perpX = -unitY
        let perpY = unitX
        let path = CGMutablePath()
        path.move(to: tip)
        path.addLine(to: CGPoint(x: baseX + perpX * width / 2, y: baseY + perpY * width / 2))
        path.addLine(to: CGPoint(x: baseX - perpX * width / 2, y: baseY - perpY * width / 2))
        path.closeSubpath()
        return path
    }

    static func drawHead(
        tip: NSPoint,
        unitX: CGFloat,
        unitY: CGFloat,
        length: CGFloat = headLength,
        width: CGFloat = headWidth,
        strokeWidth: CGFloat = headStrokeWidth,
        in context: CGContext
    ) {
        context.saveGState()
        context.addPath(headPath(tip: tip, unitX: unitX, unitY: unitY, length: length, width: width))
        context.setLineJoin(.round)
        context.setLineWidth(strokeWidth)
        context.drawPath(using: .fillStroke)
        context.restoreGState()
    }
}

// MARK: - Path smoothing

extension NSBezierPath {
    /// Append a quadratic bezier as an equivalent cubic. NSBezierPath has no
    /// native quadratic primitive, but Q(P0,C,P2) maps cleanly to
    /// C(P0, P0+2/3·(C-P0), P2+2/3·(C-P2), P2).
    private func addQuadCurveAsCubic(to endPoint: NSPoint, controlPoint c: NSPoint) {
        let start = currentPoint
        let cp1 = NSPoint(
            x: start.x + (c.x - start.x) * 2.0 / 3.0,
            y: start.y + (c.y - start.y) * 2.0 / 3.0
        )
        let cp2 = NSPoint(
            x: endPoint.x + (c.x - endPoint.x) * 2.0 / 3.0,
            y: endPoint.y + (c.y - endPoint.y) * 2.0 / 3.0
        )
        curve(to: endPoint, controlPoint1: cp1, controlPoint2: cp2)
    }

    /// Build a smooth path through `points` using midpoint quadratic
    /// smoothing — each raw point becomes a quadratic control, anchors are
    /// the midpoints between consecutive raw points, and the curve flows
    /// through them without hard corners. Tangents stay continuous at the
    /// joints because each midpoint lies on the line between its neighbouring
    /// raw points, so the quadratic and the adjacent line share a tangent.
    static func smoothed(through points: [NSPoint]) -> NSBezierPath {
        let path = NSBezierPath()
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        guard let first = points.first else { return path }
        path.move(to: first)
        if points.count == 1 { return path }
        if points.count == 2 {
            path.line(to: points[1])
            return path
        }
        let firstMid = NSPoint(
            x: (points[0].x + points[1].x) / 2,
            y: (points[0].y + points[1].y) / 2
        )
        path.line(to: firstMid)
        for i in 1..<points.count - 1 {
            let mid = NSPoint(
                x: (points[i].x + points[i + 1].x) / 2,
                y: (points[i].y + points[i + 1].y) / 2
            )
            path.addQuadCurveAsCubic(to: mid, controlPoint: points[i])
        }
        path.line(to: points[points.count - 1])
        return path
    }
}

// MARK: - Pen Annotation

struct PenAnnotation: Annotation {
    let path: NSBezierPath
    let color: NSColor
    let lineWidth: CGFloat
    var rotation: CGFloat = 0

    var boundingRect: NSRect {
        path.bounds.insetBy(dx: -lineWidth / 2, dy: -lineWidth / 2)
    }

    var supportsRotation: Bool { true }

    func draw(in context: CGContext, bounds: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        color.setStroke()
        path.lineWidth = lineWidth
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }

    func containsPoint(_ point: NSPoint) -> Bool {
        let p = unrotate(point)
        return strokedPathContains(path.cgPath, point: p, lineWidth: lineWidth)
    }

    func translated(by delta: NSPoint) -> Annotation {
        let copy = path.copy() as? NSBezierPath ?? path
        var transform = AffineTransform.identity
        transform.translate(x: delta.x, y: delta.y)
        copy.transform(using: transform)
        return PenAnnotation(path: copy, color: color, lineWidth: lineWidth, rotation: rotation)
    }

    func withRotation(_ rotation: CGFloat) -> Annotation {
        var copy = self
        copy.rotation = rotation
        return copy
    }

    func withColor(_ color: NSColor) -> Annotation {
        PenAnnotation(path: path, color: color, lineWidth: lineWidth, rotation: rotation)
    }

    func withLineWidth(_ lineWidth: CGFloat) -> Annotation {
        PenAnnotation(path: path, color: color, lineWidth: lineWidth, rotation: rotation)
    }
}

// MARK: - Marker (Highlighter) Annotation

/// Highlighter — a pen stroke painted with a semi-transparent fat brush so it
/// reads as if drawn over text with a real marker. Unlike the pen, the brush
/// width scales as `lineWidth × 6` and self-overlapping segments are drawn
/// inside a transparency layer so the alpha doesn't compound at junctions.

struct MarkerAnnotation: Annotation {
    let path: NSBezierPath
    /// User-picked color; alpha is applied at draw time.
    let color: NSColor
    /// Base width — multiplied by `MarkerAnnotation.brushScale` when drawn.
    let lineWidth: CGFloat
    var rotation: CGFloat = 0

    static let brushScale: CGFloat = 6
    static let markerAlpha: CGFloat = 0.35

    var boundingRect: NSRect {
        let inset = -lineWidth * MarkerAnnotation.brushScale / 2
        return path.bounds.insetBy(dx: inset, dy: inset)
    }

    var supportsRotation: Bool { true }

    func draw(in context: CGContext, bounds: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }

        let stroke = color.withAlphaComponent(1.0)
        stroke.setStroke()
        path.lineWidth = lineWidth * MarkerAnnotation.brushScale
        path.lineCapStyle = .round
        path.lineJoinStyle = .round

        // Paint into a transparency layer at full alpha then flatten the
        // entire layer at marker alpha so overlapping passes don't darken.
        context.setAlpha(MarkerAnnotation.markerAlpha)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        path.stroke()
        context.endTransparencyLayer()
        context.setAlpha(1.0)
    }

    func containsPoint(_ point: NSPoint) -> Bool {
        let p = unrotate(point)
        let effectiveWidth = lineWidth * MarkerAnnotation.brushScale
        return strokedPathContains(path.cgPath, point: p, lineWidth: effectiveWidth)
    }

    func translated(by delta: NSPoint) -> Annotation {
        let copy = path.copy() as? NSBezierPath ?? path
        var transform = AffineTransform.identity
        transform.translate(x: delta.x, y: delta.y)
        copy.transform(using: transform)
        return MarkerAnnotation(path: copy, color: color, lineWidth: lineWidth, rotation: rotation)
    }

    func withRotation(_ rotation: CGFloat) -> Annotation {
        var copy = self
        copy.rotation = rotation
        return copy
    }

    func withColor(_ color: NSColor) -> Annotation {
        MarkerAnnotation(path: path, color: color, lineWidth: lineWidth, rotation: rotation)
    }

    func withLineWidth(_ lineWidth: CGFloat) -> Annotation {
        MarkerAnnotation(path: path, color: color, lineWidth: lineWidth, rotation: rotation)
    }
}

// MARK: - Mosaic Annotation

struct MosaicAnnotation: Annotation {
    let rect: NSRect
    let pixelatedImage: NSImage
    let blockSize: CGFloat
    let style: MosaicStyle
    let blurRadius: CGFloat

    init(rect: NSRect, pixelatedImage: NSImage, blockSize: CGFloat,
         style: MosaicStyle = .pixelate, blurRadius: CGFloat = 12) {
        self.rect = rect
        self.pixelatedImage = pixelatedImage
        self.blockSize = blockSize
        self.style = style
        self.blurRadius = CGFloat(SCDefaults.normalizedMosaicBlurRadius(Double(blurRadius)))
    }

    var boundingRect: NSRect { rect }

    func draw(in context: CGContext, bounds: NSRect) {
        pixelatedImage.draw(in: rect)
    }

    func containsPoint(_ point: NSPoint) -> Bool {
        rect.contains(point)
    }

    func translated(by delta: NSPoint) -> Annotation {
        MosaicAnnotation(
            rect: rect.offsetBy(dx: delta.x, dy: delta.y),
            pixelatedImage: pixelatedImage,
            blockSize: blockSize,
            style: style,
            blurRadius: blurRadius
        )
    }
}

// MARK: - Spotlight Annotation

/// A transparent rectangular window surrounded by a dimming layer. Spotlight
/// annotations are composited together by `EditCanvasView`, so several
/// windows share one overlay instead of repeatedly darkening each other.

struct SpotlightAnnotation: Annotation {
    let rect: NSRect

    static let dimmingAlpha: CGFloat = 0.52
    static let cornerRadius: CGFloat = 6

    var boundingRect: NSRect { rect }

    func draw(in context: CGContext, bounds: NSRect) {
        Self.drawDimmingOverlay(highlightRects: [rect], in: context, bounds: bounds)
    }

    static func drawDimmingOverlay(
        highlightRects: [NSRect],
        in context: CGContext,
        bounds: NSRect
    ) {
        guard !highlightRects.isEmpty else { return }
        let visibleRects = highlightRects
            .map { $0.intersection(bounds) }
            .filter { !$0.isNull && $0.width > 0 && $0.height > 0 }

        context.saveGState()
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        context.setFillColor(NSColor.black.withAlphaComponent(dimmingAlpha).cgColor)
        context.fill(bounds)
        context.setBlendMode(.clear)
        for rect in visibleRects {
            let radius = min(cornerRadius, rect.width / 2, rect.height / 2)
            context.addPath(CGPath(
                roundedRect: rect,
                cornerWidth: radius,
                cornerHeight: radius,
                transform: nil
            ))
            context.fillPath()
        }
        context.endTransparencyLayer()
        context.restoreGState()
    }

    func containsPoint(_ point: NSPoint) -> Bool {
        rect.contains(point)
    }

    func translated(by delta: NSPoint) -> Annotation {
        SpotlightAnnotation(rect: rect.offsetBy(dx: delta.x, dy: delta.y))
    }

    func withRect(_ rect: NSRect) -> SpotlightAnnotation {
        SpotlightAnnotation(rect: rect)
    }
}

// MARK: - Magnifier Annotation

/// A circular magnifying-glass lens placed over the screenshot. The lens
/// samples the base image beneath `sourceCenter` (or beneath itself by
/// default) and redraws that region enlarged `zoom`× inside a plain line
/// frame. It holds a reference to the source image and re-samples it on every
/// draw, so moving or resizing the lens always shows fresh underlying pixels.

struct MagnifierAnnotation: Annotation {
    let center: NSPoint
    let radius: CGFloat
    let color: NSColor
    let lineWidth: CGFloat
    /// Magnification factor — the lens shows a `2·radius / zoom` wide region
    /// blown up to fill the `2·radius` circle.
    let zoom: CGFloat
    /// Base screenshot this lens magnifies. Sampled fresh on every draw.
    let sourceImage: NSImage
    /// Optional canvas point magnified by the lens. nil keeps the classic
    /// loupe behavior where the lens samples directly beneath its center.
    let sourceCenter: NSPoint?

    static let defaultZoom: CGFloat = 2.0
    static let minZoom: CGFloat = 1.0
    static let maxZoom: CGFloat = 6.0
    static let zoomStep: CGFloat = 0.5
    /// Smallest radius the lens may be created or resized to.
    static let minRadius: CGFloat = 16
    /// Dragging the source handle this close to the lens center resets the
    /// lens to the default "magnify what is under me" behavior.
    static let sourceResetDistance: CGFloat = 8

    var effectiveSourceCenter: NSPoint {
        sourceCenter ?? center
    }

    var boundingRect: NSRect {
        NSRect(
            x: center.x - radius,
            y: center.y - radius,
            width: radius * 2,
            height: radius * 2
        )
    }

    init(
        center: NSPoint,
        radius: CGFloat,
        color: NSColor,
        lineWidth: CGFloat,
        zoom: CGFloat,
        sourceImage: NSImage,
        sourceCenter: NSPoint? = nil
    ) {
        self.center = center
        self.radius = radius
        self.color = color
        self.lineWidth = lineWidth
        self.zoom = zoom
        self.sourceImage = sourceImage
        self.sourceCenter = sourceCenter
    }

    private static func sourceIndicatorRadius(for lensRadius: CGFloat) -> CGFloat {
        max(12, min(24, lensRadius * 0.14))
    }

    private struct DetachedSourceGeometry {
        let source: NSPoint
        let start: NSPoint
        let end: NSPoint
        let indicatorRadius: CGFloat
    }

    private var detachedSourceGeometry: DetachedSourceGeometry? {
        guard let source = sourceCenter else { return nil }
        let dx = source.x - center.x
        let dy = source.y - center.y
        let distance = hypot(dx, dy)
        let indicatorRadius = Self.sourceIndicatorRadius(for: radius)
        guard distance > radius + indicatorRadius + 2 else { return nil }

        let ux = dx / distance
        let uy = dy / distance
        return DetachedSourceGeometry(
            source: source,
            start: NSPoint(x: center.x + ux * radius, y: center.y + uy * radius),
            end: NSPoint(x: source.x - ux * indicatorRadius, y: source.y - uy * indicatorRadius),
            indicatorRadius: indicatorRadius
        )
    }

    func draw(in context: CGContext, bounds: NSRect) {
        guard radius > 6, let nsContext = NSGraphicsContext.current else { return }

        let squareRect = boundingRect
        let circle = NSBezierPath(ovalIn: squareRect)

        if let geometry = detachedSourceGeometry {
            drawSourceConnector(geometry, in: context)
        }

        // 1. Magnified content, clipped to the circle. The source region is
        // `2·radius / zoom` wide in canvas coords, centered on the lens; map
        // it into the source image's coordinate space and blow it up to fill.
        NSGraphicsContext.saveGraphicsState()
        circle.addClip()
        let imgSize = sourceImage.size
        let scaleX = bounds.width > 0 ? imgSize.width / bounds.width : 1
        let scaleY = bounds.height > 0 ? imgSize.height / bounds.height : 1
        let srcSize = (radius * 2) / max(zoom, 1)
        let sampleCenter = effectiveSourceCenter
        let fromRect = NSRect(
            x: (sampleCenter.x - srcSize / 2) * scaleX,
            y: (sampleCenter.y - srcSize / 2) * scaleY,
            width: srcSize * scaleX,
            height: srcSize * scaleY
        )
        nsContext.imageInterpolation = .high
        sourceImage.draw(in: squareRect, from: fromRect, operation: .sourceOver, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()

        // 2. Plain annotation stroke, matching rectangle / ellipse tools.
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(lineWidth)
        context.strokeEllipse(in: squareRect)

        if let geometry = detachedSourceGeometry {
            drawSourceIndicator(geometry, in: context)
        }
    }

    private func drawSourceConnector(
        _ geometry: DetachedSourceGeometry,
        in context: CGContext
    ) {
        context.saveGState()
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(lineWidth)
        context.setLineCap(.butt)
        context.move(to: geometry.start)
        context.addLine(to: geometry.end)
        context.strokePath()
        context.restoreGState()
    }

    private func drawSourceIndicator(
        _ geometry: DetachedSourceGeometry,
        in context: CGContext
    ) {
        let rect = NSRect(
            x: geometry.source.x - geometry.indicatorRadius,
            y: geometry.source.y - geometry.indicatorRadius,
            width: geometry.indicatorRadius * 2,
            height: geometry.indicatorRadius * 2
        )
        context.saveGState()
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(lineWidth)
        context.strokeEllipse(in: rect)
        context.restoreGState()
    }

    func containsPoint(_ point: NSPoint) -> Bool {
        if hypot(point.x - center.x, point.y - center.y) <= radius {
            return true
        }
        guard let geometry = detachedSourceGeometry else { return false }
        if hypot(point.x - geometry.source.x, point.y - geometry.source.y) <= geometry.indicatorRadius + 5 {
            return true
        }
        return distanceFrom(point, toSegmentFrom: geometry.start, to: geometry.end) <= 6
    }

    func translated(by delta: NSPoint) -> Annotation {
        MagnifierAnnotation(
            center: NSPoint(x: center.x + delta.x, y: center.y + delta.y),
            radius: radius,
            color: color,
            lineWidth: lineWidth,
            zoom: zoom,
            sourceImage: sourceImage,
            sourceCenter: sourceCenter
        )
    }

    func translatedPreservingSourceFocus(by delta: NSPoint) -> MagnifierAnnotation {
        MagnifierAnnotation(
            center: NSPoint(x: center.x + delta.x, y: center.y + delta.y),
            radius: radius,
            color: color,
            lineWidth: lineWidth,
            zoom: zoom,
            sourceImage: sourceImage,
            sourceCenter: effectiveSourceCenter
        )
    }

    func withRadius(_ radius: CGFloat) -> MagnifierAnnotation {
        MagnifierAnnotation(
            center: center,
            radius: radius,
            color: color,
            lineWidth: lineWidth,
            zoom: zoom,
            sourceImage: sourceImage,
            sourceCenter: sourceCenter
        )
    }

    func withSourceCenter(_ sourceCenter: NSPoint?) -> MagnifierAnnotation {
        MagnifierAnnotation(
            center: center,
            radius: radius,
            color: color,
            lineWidth: lineWidth,
            zoom: zoom,
            sourceImage: sourceImage,
            sourceCenter: sourceCenter
        )
    }

    func withZoom(_ zoom: CGFloat) -> MagnifierAnnotation {
        MagnifierAnnotation(
            center: center,
            radius: radius,
            color: color,
            lineWidth: lineWidth,
            zoom: min(max(zoom, Self.minZoom), Self.maxZoom),
            sourceImage: sourceImage,
            sourceCenter: sourceCenter
        )
    }

    func withColor(_ color: NSColor) -> Annotation {
        MagnifierAnnotation(
            center: center,
            radius: radius,
            color: color,
            lineWidth: lineWidth,
            zoom: zoom,
            sourceImage: sourceImage,
            sourceCenter: sourceCenter
        )
    }

    func withLineWidth(_ lineWidth: CGFloat) -> Annotation {
        MagnifierAnnotation(
            center: center,
            radius: radius,
            color: color,
            lineWidth: lineWidth,
            zoom: zoom,
            sourceImage: sourceImage,
            sourceCenter: sourceCenter
        )
    }
}

#endif
