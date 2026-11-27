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
}

@MainActor
@Observable
final class CaptureEdits {
    private struct Snapshot {
        let image: CGImage
        let marks: [ImageMark]
    }

    private(set) var image: CGImage
    private(set) var marks: [ImageMark] = []
    private(set) var pixelated: CGImage?
    private(set) var blurred: CGImage?
    private var back: [Snapshot] = []
    private var forward: [Snapshot] = []

    var tool: MarkTool = .arrow
    var color = Color.red
    var thickness = 4.0
    var label = ""
    var beautify = false
    var padding = 30.0
    var background = Color.indigo
    var draft: ImageMark?

    var canUndo: Bool { !back.isEmpty }
    var canRedo: Bool { !forward.isEmpty }

    private static let ciContext = CIContext()

    init(_ image: CGImage) { self.image = image }

    func reset(_ image: CGImage) {
        back.removeAll()
        forward.removeAll()
        self.image = image
        self.pixelated = nil
        self.blurred = nil
        marks = []
        draft = nil
        beautify = false
    }

    func begin(at point: CGPoint) {
        let text = tool == .number ? String(marks.filter { $0.tool == .number }.count + 1) : label
        preparePixelation(for: tool)
        draft = ImageMark(tool: tool, points: [point, point], color: color, width: thickness, text: text)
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
            pixelated = nil
        } else {
            checkpoint()
            marks.append(draft)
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
        pixelated = nil
        blurred = nil
    }

    func undo() {
        guard let restore = back.popLast() else { return }
        forward.append(Snapshot(image: image, marks: marks))
        apply(restore)
    }

    func redo() {
        guard let restore = forward.popLast() else { return }
        back.append(Snapshot(image: image, marks: marks))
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
        let content = ScreenshotCanvas(image: image, pixelated: pixelated, blurred: blurred, marks: marks)
            .frame(width: width * scale, height: height * scale)
            .clipShape(RoundedRectangle(cornerRadius: decorated ? 12 * scale : 0))
            .shadow(color: decorated ? .black.opacity(0.28) : .clear, radius: 9 * scale, y: 5 * scale)
            .padding(margin * scale)
            .background(decorated ? background.gradient : Color.clear.gradient)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 1
        return renderer.cgImage
    }

    /// Redaction views are rendered from a whole-image filtered copy that the mark only clips into.
    private func preparePixelation(for tool: MarkTool) {
        switch tool {
        case .mosaic: prepareMosaic()
        case .blur: prepareBlur()
        default: break
        }
    }

    private func prepareMosaic() {
        guard pixelated == nil else { return }
        let input = CIImage(cgImage: image)
        let filter = CIFilter.pixellate()
        filter.inputImage = input
        filter.scale = 14
        if let output = filter.outputImage {
            pixelated = Self.ciContext.createCGImage(output, from: input.extent)
        }
    }

    private func prepareBlur() {
        guard blurred == nil else { return }
        let input = CIImage(cgImage: image)
        let filter = CIFilter.gaussianBlur()
        // Clamping first keeps the image edges from darkening into transparent pixels.
        filter.inputImage = input.clampedToExtent()
        filter.radius = 20
        if let output = filter.outputImage {
            blurred = Self.ciContext.createCGImage(output, from: input.extent)
        }
    }

    private func checkpoint() {
        back.append(Snapshot(image: image, marks: marks))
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
            pixelated = nil
            blurred = nil
        }
        image = snapshot.image
        marks = snapshot.marks
        if marks.contains(where: { $0.tool == .mosaic }) { prepareMosaic() }
        if marks.contains(where: { $0.tool == .blur }) { prepareBlur() }
    }

    fileprivate static func rectangle(_ a: CGPoint, _ b: CGPoint, width: CGFloat, height: CGFloat) -> CGRect {
        CGRect(x: min(a.x, b.x) * width, y: min(a.y, b.y) * height,
               width: abs(a.x - b.x) * width, height: abs(a.y - b.y) * height)
    }
}

struct ScreenshotCanvas: View {
    let image: CGImage
    let pixelated: CGImage?
    let blurred: CGImage?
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
            graphics.draw(Text(mark.text).font(.system(size: r, weight: .bold)).foregroundColor(.white), at: a)
        case .mosaic:
            if let pixelated {
                var clipped = graphics
                clipped.clip(to: Path(rect))
                clipped.draw(Image(decorative: pixelated, scale: 1), in: border)
            }
        case .blur:
            if let blurred {
                var clipped = graphics
                clipped.clip(to: Path(rect))
                clipped.draw(Image(decorative: blurred, scale: 1), in: border)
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
