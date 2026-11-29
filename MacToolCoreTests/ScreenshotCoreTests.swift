import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import MacTool

final class ScreenshotCoreTests: XCTestCase {
    func testStitchKeepsOnlyNewRows() async throws {
        let top = try frame(start: 0)
        let next = try frame(start: 24)
        let builder = ScrollImageBuilder()
        guard case .appended(1) = await builder.append(top) else { return XCTFail("First frame was rejected") }
        guard case .unchanged = await builder.append(top) else { return XCTFail("Identical frame was appended") }
        guard case .appended(2) = await builder.append(next, expectedFraction: 0.25) else {
            return XCTFail("Overlapping frame was rejected")
        }
        let result = await builder.render()
        let image = try XCTUnwrap(result)
        XCTAssertEqual(image.width, 72)
        XCTAssertEqual(image.height, 120)
    }

    func testExternalServiceRequiresHTTPS() throws {
        XCTAssertNoThrow(try ScreenshotHTTP.endpoint("https://example.test/v1"))
        XCTAssertNoThrow(try ScreenshotHTTP.endpoint("http://localhost:11434/api/chat"))
        XCTAssertThrowsError(try ScreenshotHTTP.endpoint("http://example.test/v1"))
        XCTAssertThrowsError(try ScreenshotHTTP.endpoint("https://user:pw@example.test/v1"))
        XCTAssertThrowsError(try ScreenshotHTTP.endpoint("https://example.test/v1#hidden"))
    }

    func testCropPreservesRetinaBackingAndClipsToImage() throws {
        let source = try frame(start: 0)
        let image = NSImage(cgImage: source, size: NSSize(width: 36, height: 48))
        let crop = try XCTUnwrap(FixedImageCropRenderer.crop(image, to: NSRect(x: 8, y: 10, width: 16, height: 20)))
        let bitmap = try XCTUnwrap(crop.cgImagePreservingBacking())
        XCTAssertEqual(crop.size, NSSize(width: 16, height: 20))
        XCTAssertEqual(bitmap.width, 32)
        XCTAssertEqual(bitmap.height, 40)
        XCTAssertNil(FixedImageCropRenderer.crop(image, to: NSRect(x: 100, y: 100, width: 10, height: 10)))
    }

    func testRotatePreservesPixelsAndFourTurnsRestoreOrientation() throws {
        let image = NSImage(cgImage: try frame(start: 0), size: NSSize(width: 36, height: 48))
        let rotated = try XCTUnwrap(ImageRotation.left.render(image)?.cgImagePreservingBacking())
        XCTAssertEqual(rotated.width, 96)
        XCTAssertEqual(rotated.height, 72)
        var rotation = ImageRotation.none
        for _ in 0..<4 { rotation = rotation.turned(clockwise: true) }
        XCTAssertEqual(rotation.orientedSize(image.size), image.size)
        XCTAssertEqual(rotation.transform(for: image.size), .identity)
    }

    func testToolbarStaysOnScreenNearBottomEdge() {
        let bounds = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let selection = NSRect(x: 1260, y: 2, width: 160, height: 140)
        let toolbar = EditorToolbarPlacement.primaryToolbarRect(
            referenceRect: selection, in: bounds, size: NSSize(width: 1000, height: 48), topSafeInset: 32
        )
        XCTAssertTrue(bounds.contains(toolbar))
        XCTAssertGreaterThan(toolbar.minY, selection.maxY)
    }

    func testScreenshotLocalizationIsBundled() throws {
        let resource = try XCTUnwrap(Bundle.main.url(forResource: "Screenshot", withExtension: "strings", subdirectory: nil, localization: "zh-Hans"))
        let data = try Data(contentsOf: resource)
        let strings = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
        XCTAssertEqual(strings["tipRectangle"], "矩形")
        XCTAssertNotNil(strings["tipConfirm"])
    }

    private func frame(start: Int) throws -> CGImage {
        let width = 72
        let height = 96
        var data = Data(count: width * height * 4)
        data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for y in 0..<height {
                for x in 0..<width {
                    let position = (y * width + x) * 4
                    let sequence = start + y
                    let shade = UInt8((sequence * 41 + sequence * sequence * 11 + x * 19) % 251)
                    for channel in 0...2 { bytes[position + channel] = shade }
                    bytes[position + 3] = 255
                }
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
        return try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
    }
}
