#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import Observation
import SwiftUI
import UniformTypeIdentifiers

enum MarkTool: String, CaseIterable, Identifiable {
    case pen, highlighter, line, arrow, rectangle, ellipse, text, number, mosaic, blur, crop
    var id: Self { self }

    var title: String {
        switch self {
        case .pen: "画笔"
        case .highlighter: "荧光笔"
        case .line: "直线"
        case .arrow: "箭头"
        case .rectangle: "矩形"
        case .ellipse: "椭圆"
        case .text: "文字"
        case .number: "序号"
        case .mosaic: "马赛克"
        case .blur: "模糊"
        case .crop: "裁剪"
        }
    }

    var icon: String {
        switch self {
        case .pen: "pencil.tip"
        case .highlighter: "highlighter"
        case .line: "line.diagonal"
        case .arrow: "arrow.up.right"
        case .rectangle: "rectangle"
        case .ellipse: "oval"
        case .text: "textformat"
        case .number: "number.circle"
        case .mosaic: "square.grid.3x3.fill"
        case .blur: "camera.filters"
        case .crop: "crop"
        }
    }
}

struct ImageMark {
    let tool: MarkTool
    var points: [CGPoint]
    let color: Color
    let width: CGFloat
    let text: String
    /// Step number of a `.number` badge. Derived from the circuit cursor, never from `text`.
    var number: Int?
    /// Redaction strength, so undo/redo re-renders the badge with the strength it was drawn at.
    var privacy: Privacy = .medium
}

/// Redaction strength, per the M1 contract `Privacy { pixelate(block), blur(radius) }`.
enum Privacy: String, CaseIterable, Identifiable {
    case light, medium, strong

    var id: Self { self }

    var title: String {
        switch self {
        case .light: "低"
        case .medium: "中"
        case .strong: "高"
        }
    }

    /// Edge length of one mosaic block.
    var block: CGFloat {
        switch self {
        case .light: 8
        case .medium: 14
        case .strong: 22
        }
    }

    /// Gaussian blur radius.
    var radius: CGFloat {
        switch self {
        case .light: 10
        case .medium: 20
        case .strong: 32
        }
    }
}

/// Cache key of a pre-rendered redaction layer.
struct PrivacyKey: Hashable {
    let tool: MarkTool
    let privacy: Privacy
}

@MainActor
@Observable
final class CaptureEdits {
    private struct Snapshot {
        let image: CGImage
        let marks: [ImageMark]
        let nextNumber: Int
    }

    /// Redaction layers are expensive, so at most two are kept — one per strength
    /// in use; redraws of an evicted strength regenerate it on demand.
    private static let redactionLimit = 2
    private static let ciContext = CIContext()

    private(set) var image: CGImage
    private(set) var marks: [ImageMark] = []
    private(set) var nextNumber = 1
    private(set) var redactions: [PrivacyKey: CGImage] = [:]
    private var redactionOrder: [PrivacyKey] = []
    private var back: [Snapshot] = []
    private var forward: [Snapshot] = []

    var tool: MarkTool = .arrow
    var color = Color.red
    var thickness = 4.0
    var label = ""
    var privacy: Privacy = .medium
    var beautify = false
    var padding = 30.0
    var background = Color.indigo
    var draft: ImageMark?

    var canUndo: Bool { !back.isEmpty }
    var canRedo: Bool { !forward.isEmpty }

    init(_ image: CGImage) { self.image = image }

    func reset(_ image: CGImage) {
        back.removeAll()
        forward.removeAll()
        self.image = image
        clearRedactions()
        marks = []
        nextNumber = 1
        draft = nil
        beautify = false
    }

    func begin(at point: CGPoint) {
        prepareRedaction(for: tool)
        let number = tool == .number ? nextNumber : nil
        draft = ImageMark(tool: tool, points: [point, point], color: color, width: thickness,
                          text: tool == .number ? "" : label, number: number, privacy: privacy)
    }

    func extend(to point: CGPoint) {
        guard let current = draft else { return }
        if current.tool == .pen || current.tool == .highlighter {
            if current.points.count < 5000 { draft?.points.append(point) }
        } else {
            draft?.points[1] = point
        }
    }

    func finish() {
        guard let draft else { return }
        self.draft = nil
        if draft.tool == .text && draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
        if draft.tool == .crop {
            guard let first = draft.points.first, let last = draft.points.last,
                  let composite = render(beautified: false) else { return }
            let rect = Self.rectangle(first, last, width: CGFloat(image.width), height: CGFloat(image.height)).integral
            guard rect.width > 2, rect.height > 2, let selected = composite.cropping(to: rect) else { return }
            checkpoint()
            image = selected
            marks = []
            clearRedactions()
            nextNumber = 1
        } else {
            checkpoint()
            marks.append(draft)
            if draft.tool == .number { nextNumber += 1 }
        }
    }

    func rotate() {
        guard let output = render(beautified: false), let context = CGContext(
            data: nil, width: output.height, height: output.width, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }
        context.translateBy(x: CGFloat(output.height), y: 0)
        context.rotate(by: .pi / 2)
        context.draw(output, in: CGRect(x: 0, y: 0, width: output.width, height: output.height))
        guard let rotated = context.makeImage() else { return }
        checkpoint()
        image = rotated
        marks.removeAll()
        clearRedactions()
        nextNumber = 1
    }

    func undo() {
        guard let restore = back.popLast() else { return }
        forward.append(Snapshot(image: image, marks: marks, nextNumber: nextNumber))
        apply(restore)
    }

    func redo() {
        guard let restore = forward.popLast() else { return }
        back.append(Snapshot(image: image, marks: marks, nextNumber: nextNumber))
        apply(restore)
    }

    func render(beautified: Bool? = nil) -> CGImage? {
        let decorated = beautified ?? beautify
        if marks.isEmpty && !decorated { return image }

        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let margin = decorated ? padding : 0
        let extraArea = (width + 2 * margin) * (height + 2 * margin)
        let scale = min(1, sqrt(Double(ScreenImageSource.pixelLimit) / extraArea))
        let content = ScreenshotCanvas(image: image, redactions: redactions, marks: marks)
            .frame(width: width * scale, height: height * scale)
            .clipShape(RoundedRectangle(cornerRadius: decorated ? 12 * scale : 0))
            .shadow(color: decorated ? .black.opacity(0.28) : .clear, radius: 9 * scale, y: 5 * scale)
            .padding(margin * scale)
            .background(decorated ? background.gradient : Color.clear.gradient)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 1
        return renderer.cgImage
    }

    /// Redaction layers are filtered whole-image copies that a mark only clips into.
    private func prepareRedaction(for tool: MarkTool) {
        guard tool == .mosaic || tool == .blur else { return }
        _ = redaction(for: PrivacyKey(tool: tool, privacy: privacy), of: image)
    }

    private func ensureRedactions(for marks: [ImageMark]) {
        for mark in marks where mark.tool == .mosaic || mark.tool == .blur {
            _ = redaction(for: PrivacyKey(tool: mark.tool, privacy: mark.privacy), of: image)
        }
    }

    @discardableResult
    private func redaction(for key: PrivacyKey, of source: CGImage) -> CGImage? {
        if let cached = redactions[key] { return cached }
        guard let filtered = Self.filtered(source, key: key) else { return nil }
        redactions[key] = filtered
        redactionOrder.removeAll { $0 == key }
        redactionOrder.append(key)
        while redactionOrder.count > Self.redactionLimit {
            redactions[redactionOrder.removeFirst()] = nil
        }
        return filtered
    }

    private static func filtered(_ image: CGImage, key: PrivacyKey) -> CGImage? {
        let input = CIImage(cgImage: image)
        let output: CIImage?
        switch key.tool {
        case .mosaic:
            let filter = CIFilter.pixellate()
            filter.inputImage = input
            filter.scale = Float(key.privacy.block)
            output = filter.outputImage
        case .blur:
            let filter = CIFilter.gaussianBlur()
            // Clamping first keeps the image edges from darkening into transparent pixels.
            filter.inputImage = input.clampedToExtent()
            filter.radius = Float(key.privacy.radius)
            output = filter.outputImage
        default:
            output = nil
        }
        guard let output else { return nil }
        return ciContext.createCGImage(output, from: input.extent)
    }

    private func clearRedactions() {
        redactions.removeAll()
        redactionOrder.removeAll()
    }

    private func checkpoint() {
        back.append(Snapshot(image: image, marks: marks, nextNumber: nextNumber))
        if back.count > 25 { back.removeFirst(back.count - 25) }
        var unique = Set<ObjectIdentifier>()
        unique.insert(ObjectIdentifier(image))
        // Limit expensive crop and rotation undo snapshots by pixel count.
        var pixelCount = image.width * image.height
        var keepFrom = back.startIndex
        for index in back.indices.reversed() {
            let previous = back[index].image
            if unique.insert(ObjectIdentifier(previous)).inserted { pixelCount += previous.width * previous.height }
            if pixelCount > 50_000_000 { keepFrom = index + 1; break }
        }
        if keepFrom > back.startIndex { back.removeFirst(keepFrom) }
        forward.removeAll()
    }

    private func apply(_ snapshot: Snapshot) {
        if image !== snapshot.image {
            clearRedactions()
        }
        image = snapshot.image
        marks = snapshot.marks
        nextNumber = snapshot.nextNumber
        ensureRedactions(for: snapshot.marks)
    }

    fileprivate static func rectangle(_ a: CGPoint, _ b: CGPoint, width: CGFloat, height: CGFloat) -> CGRect {
        CGRect(x: min(a.x, b.x) * width, y: min(a.y, b.y) * height,
               width: abs(a.x - b.x) * width, height: abs(a.y - b.y) * height)
    }
}

struct ScreenshotCanvas: View {
    let image: CGImage
    let redactions: [PrivacyKey: CGImage]
    let marks: [ImageMark]

    var body: some View {
        Canvas { graphics, size in
            let border = CGRect(origin: .zero, size: size)
            graphics.draw(Image(decorative: image, scale: 1), in: border)
            for mark in marks {
                draw(mark, using: graphics, size: size, in: border)
            }
        }
    }

    /// Falls back to another cached layer of the same tool when the exact strength
    /// was evicted, so a redaction never silently disappears from the canvas.
    private func redaction(for mark: ImageMark) -> CGImage? {
        if let exact = redactions[PrivacyKey(tool: mark.tool, privacy: mark.privacy)] { return exact }
        return redactions.first { $0.key.tool == mark.tool }?.value
    }

    private func draw(_ mark: ImageMark, using graphics: GraphicsContext, size: CGSize, in border: CGRect) {
        guard let start = mark.points.first, let end = mark.points.last else { return }
        let a = CGPoint(x: start.x * size.width, y: start.y * size.height)
        let b = CGPoint(x: end.x * size.width, y: end.y * size.height)
        let rect = CaptureEdits.rectangle(start, end, width: size.width, height: size.height)
        let width = mark.width * max(0.75, size.width / 950)
        let stroke = StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)

        switch mark.tool {
        case .pen, .highlighter:
            let path = Path { path in
                path.move(to: a)
                for point in mark.points.dropFirst() {
                    path.addLine(to: CGPoint(x: point.x * size.width, y: point.y * size.height))
                }
            }
            let opacity = mark.tool == .highlighter ? 0.38 : 1
            let size = mark.tool == .highlighter ? width * 4 : width
            graphics.stroke(path, with: .color(mark.color.opacity(opacity)), style: StrokeStyle(lineWidth: size, lineCap: .round, lineJoin: .round))
        case .line, .arrow:
            let path = Path { path in
                path.move(to: a)
                path.addLine(to: b)
                if mark.tool == .arrow {
                    let angle = atan2(b.y - a.y, b.x - a.x)
                    for turn in [-Double.pi / 6, Double.pi / 6] {
                        path.move(to: b)
                        path.addLine(to: CGPoint(x: b.x - cos(angle + turn) * width * 4.5,
                                                 y: b.y - sin(angle + turn) * width * 4.5))
                    }
                }
            }
            graphics.stroke(path, with: .color(mark.color), style: stroke)
        case .rectangle, .ellipse:
            let path = mark.tool == .ellipse ? Path(ellipseIn: rect) : Path(rect)
            graphics.stroke(path, with: .color(mark.color), style: stroke)
        case .text:
            graphics.draw(Text(mark.text).font(.system(size: width * 5, weight: .semibold))
                .foregroundColor(mark.color), at: a, anchor: .topLeading)
        case .number:
            let r = max(9, width * 3)
            graphics.fill(Path(ellipseIn: CGRect(x: a.x - r, y: a.y - r, width: r * 2, height: r * 2)), with: .color(mark.color))
            graphics.draw(Text(String(mark.number ?? 0)).font(.system(size: r, weight: .bold)).foregroundColor(.white), at: a)
        case .mosaic, .blur:
            if let layer = redaction(for: mark) {
                var clipped = graphics
                clipped.clip(to: Path(rect))
                clipped.draw(Image(decorative: layer, scale: 1), in: border)
            }
        case .crop:
            graphics.stroke(Path(rect), with: .color(.white), style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
        }
    }
}

enum CaptureFiles {
    enum Format: String, CaseIterable, Identifiable {
        case png, jpeg
        var id: Self { self }
        var type: UTType { self == .png ? .png : .jpeg }
        var fileExtension: String { self == .png ? "png" : "jpg" }
    }

    static func data(_ image: CGImage, format: Format = .png) throws -> Data {
        let bytes = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(bytes, format.type.identifier as CFString, 1, nil) else {
            throw CaptureError.encoding
        }
        let properties = format == .jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary : nil
        CGImageDestinationAddImage(writer, image, properties)
        guard CGImageDestinationFinalize(writer) else { throw CaptureError.encoding }
        return bytes as Data
    }

    static func suggestedName(_ format: Format = .png) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss-SSS"
        return "MacTool-\(formatter.string(from: Date())).\(format.fileExtension)"
    }

    @MainActor
    static func copy(_ image: CGImage) throws {
        let png = try data(image)
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setData(png, forType: .png) else { throw CaptureError.encoding }
    }

    static func read(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 6000,
            kCGImageSourceCreateThumbnailWithTransform: true
        ] as CFDictionary)
    }
}

#endif
