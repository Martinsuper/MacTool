import CoreGraphics
import Foundation
@testable import NativeFeatureRuntime
import XCTest

final class ScreenshotAnnotationTests: XCTestCase {
    @MainActor
    func testArrowNumberMosaicAndBlurSupportUndoRedo() throws {
        let edits = CaptureEdits(try makeImage())
        let arrows: [(CGPoint, CGPoint)] = [(CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.8, y: 0.5))]

        edits.tool = .arrow
        edits.begin(at: arrows[0].0)
        edits.extend(to: arrows[0].1)
        edits.finish()

        edits.tool = .number
        edits.begin(at: CGPoint(x: 0.2, y: 0.2))
        edits.finish()

        edits.tool = .mosaic
        edits.begin(at: CGPoint(x: 0.3, y: 0.3))
        edits.extend(to: CGPoint(x: 0.6, y: 0.6))
        edits.finish()

        edits.tool = .blur
        edits.begin(at: CGPoint(x: 0.5, y: 0.5))
        edits.extend(to: CGPoint(x: 0.9, y: 0.9))
        edits.finish()

        XCTAssertEqual(edits.marks.map(\.tool), [.arrow, .number, .mosaic, .blur])
        XCTAssertEqual(edits.marks.first(where: { $0.tool == .number })?.number, 1)
        XCTAssertEqual(edits.marks.first(where: { $0.tool == .number })?.text, "")
        XCTAssertNotNil(edits.redactions[PrivacyKey(tool: .mosaic, privacy: .medium)])
        XCTAssertNotNil(edits.redactions[PrivacyKey(tool: .blur, privacy: .medium)])
        XCTAssertEqual(edits.nextNumber, 2)
        XCTAssertTrue(edits.canUndo)

        for _ in 0..<4 { edits.undo() }
        XCTAssertEqual(edits.marks.count, 0)
        XCTAssertFalse(edits.canUndo)
        XCTAssertTrue(edits.canRedo)

        for _ in 0..<4 { edits.redo() }
        XCTAssertEqual(edits.marks.map(\.tool), [.arrow, .number, .mosaic, .blur])
        XCTAssertFalse(edits.canRedo)

        edits.undo()
        edits.tool = .arrow
        edits.begin(at: CGPoint(x: 0.2, y: 0.7))
        edits.extend(to: CGPoint(x: 0.7, y: 0.9))
        edits.finish()
        XCTAssertFalse(edits.canRedo, "A new mark must clear the redo stack")
    }

    @MainActor
    func testNumberAnnotationStepsForward() throws {
        let edits = CaptureEdits(try makeImage())
        edits.tool = .number
        for index in 1...3 {
            edits.begin(at: CGPoint(x: 0.1 * CGFloat(index), y: 0.2))
            edits.finish()
        }
        XCTAssertEqual(edits.marks.compactMap(\.number), [1, 2, 3])
        XCTAssertEqual(edits.nextNumber, 4)
    }

    @MainActor
    func testNumberCursorIsRestoredByUndoAndRedo() throws {
        let edits = CaptureEdits(try makeImage())
        edits.tool = .number
        for index in 1...3 {
            edits.begin(at: CGPoint(x: 0.1 * CGFloat(index), y: 0.2))
            edits.finish()
        }
        edits.undo()
        edits.undo()
        XCTAssertEqual(edits.nextNumber, 2)

        edits.begin(at: CGPoint(x: 0.5, y: 0.5))
        edits.finish()
        XCTAssertEqual(edits.marks.compactMap(\.number), [1, 2])
        XCTAssertEqual(edits.nextNumber, 3)

        edits.undo()
        edits.redo()
        XCTAssertEqual(edits.marks.compactMap(\.number), [1, 2])
        XCTAssertEqual(edits.nextNumber, 3)
    }

    @MainActor
    func testPrivacyStrengthChangesRedactionAndCacheStaysCapped() throws {
        let base = try makeImage()
        let region = CGRect(x: 30, y: 20, width: 90, height: 70)

        let light = CaptureEdits(base)
        light.privacy = .light
        light.tool = .blur
        light.begin(at: CGPoint(x: 0.1, y: 0.1))
        light.extend(to: CGPoint(x: 0.9, y: 0.9))
        light.finish()
        let lightImage = try XCTUnwrap(light.render(beautified: false))

        let strong = CaptureEdits(base)
        strong.privacy = .strong
        strong.tool = .blur
        strong.begin(at: CGPoint(x: 0.1, y: 0.1))
        strong.extend(to: CGPoint(x: 0.9, y: 0.9))
        strong.finish()
        let strongImage = try XCTUnwrap(strong.render(beautified: false))

        XCTAssertLessThan(try variance(strongImage, in: region), try variance(lightImage, in: region))

        for privacy in Privacy.allCases {
            light.privacy = privacy
            light.tool = .mosaic
            light.begin(at: CGPoint(x: 0.2, y: 0.2))
            light.extend(to: CGPoint(x: 0.4, y: 0.4))
            light.finish()
        }
        XCTAssertLessThanOrEqual(light.redactions.count, 2, "Redaction cache must stay bounded")
        XCTAssertEqual(light.privacy, .strong)
    }

    @MainActor
    func testRenderIsStableAcrossUndoRedo() throws {
        let edits = CaptureEdits(try makeImage())
        edits.tool = .arrow
        edits.begin(at: CGPoint(x: 0.1, y: 0.2))
        edits.extend(to: CGPoint(x: 0.9, y: 0.4))
        edits.finish()
        edits.tool = .blur
        edits.begin(at: CGPoint(x: 0.2, y: 0.5))
        edits.extend(to: CGPoint(x: 0.7, y: 0.9))
        edits.finish()

        let first = try XCTUnwrap(edits.render(beautified: false))
        edits.undo()
        edits.redo()
        let second = try XCTUnwrap(edits.render(beautified: false))

        XCTAssertEqual(first.width, second.width)
        XCTAssertEqual(first.height, second.height)
        XCTAssertEqual(try pixels(first), try pixels(second), "Redrawing after undo/redo must match the editor preview")
    }

    @MainActor
    func testRedactionToolsActuallyChangePixels() throws {
        let base = try makeImage()
        let edits = CaptureEdits(base)
        edits.tool = .mosaic
        edits.begin(at: CGPoint(x: 0.2, y: 0.2))
        edits.extend(to: CGPoint(x: 0.8, y: 0.8))
        edits.finish()
        let mosaic = try XCTUnwrap(edits.render(beautified: false))
        XCTAssertNotEqual(try pixels(mosaic), try pixels(base))

        edits.undo()
        edits.tool = .blur
        edits.begin(at: CGPoint(x: 0.2, y: 0.2))
        edits.extend(to: CGPoint(x: 0.8, y: 0.8))
        edits.finish()
        let blurred = try XCTUnwrap(edits.render(beautified: false))
        XCTAssertNotEqual(try pixels(blurred), try pixels(base))
        XCTAssertNotEqual(try pixels(blurred), try pixels(mosaic))
    }

    @MainActor
    func testCropKeepsUndoSnapshot() throws {
        let edits = CaptureEdits(try makeImage(width: 200, height: 160))
        edits.tool = .crop
        edits.begin(at: CGPoint(x: 0.25, y: 0.25))
        edits.extend(to: CGPoint(x: 0.75, y: 0.75))
        edits.finish()
        XCTAssertEqual(edits.image.width, 100)
        XCTAssertEqual(edits.image.height, 80)
        edits.undo()
        XCTAssertEqual(edits.image.width, 200)
        XCTAssertEqual(edits.image.height, 160)
    }

    @MainActor
    func testBlurLowersRegionVariance() throws {
        let base = try makeImage()
        let edits = CaptureEdits(base)
        edits.tool = .blur
        edits.begin(at: CGPoint(x: 0.15, y: 0.15))
        edits.extend(to: CGPoint(x: 0.85, y: 0.85))
        edits.finish()
        let blurred = try XCTUnwrap(edits.render(beautified: false))

        let region = CGRect(x: 40, y: 30, width: 80, height: 60)
        XCTAssertLessThan(try variance(blurred, in: region), try variance(base, in: region) * 0.5,
                          "A blurred region must be much flatter than the source")
    }

    @MainActor
    func testUndoRestoresPreviousExportByteForByte() throws {
        let edits = CaptureEdits(try makeImage())
        edits.tool = .arrow
        edits.begin(at: CGPoint(x: 0.1, y: 0.2))
        edits.extend(to: CGPoint(x: 0.9, y: 0.4))
        edits.finish()
        let before = try XCTUnwrap(edits.render(beautified: false))

        edits.tool = .blur
        edits.begin(at: CGPoint(x: 0.2, y: 0.5))
        edits.extend(to: CGPoint(x: 0.8, y: 0.9))
        edits.finish()
        edits.undo()

        let after = try XCTUnwrap(edits.render(beautified: false))
        XCTAssertEqual(try pixels(before), try pixels(after))
    }

    private func makeImage(width: Int = 160, height: Int = 120) throws -> CGImage {
        var data = Data(count: width * height * 4)
        data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for y in 0..<height {
                for x in 0..<width {
                    let position = (y * width + x) * 4
                    bytes[position] = UInt8((x * 7 + y * 3) % 251)
                    bytes[position + 1] = UInt8((x * 2 + y * 11) % 241)
                    bytes[position + 2] = UInt8((x + y * 5) % 231)
                    bytes[position + 3] = 255
                }
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
        return try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
    }

    private func pixels(_ image: CGImage) throws -> Data {
        var data = Data(count: image.width * image.height * 4)
        let context = data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> CGContext? in
            CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                      bitsPerComponent: 8, bytesPerRow: image.width * 4,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        }
        let drawing = try XCTUnwrap(context)
        drawing.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return data
    }

    private func variance(_ image: CGImage, in rect: CGRect) throws -> Double {
        let data = try pixels(image)
        var values: [Double] = []
        for y in Int(rect.minY)..<Int(rect.maxY) {
            for x in Int(rect.minX)..<Int(rect.maxX) {
                let index = (y * image.width + x) * 4
                values.append((Double(data[index]) + Double(data[index + 1]) + Double(data[index + 2])) / 3)
            }
        }
        let mean = values.reduce(0, +) / Double(values.count)
        return values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
    }
}
