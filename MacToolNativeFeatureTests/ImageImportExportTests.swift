import AppKit
import CoreGraphics
import Foundation
import ImageIO
@testable import NativeFeatureRuntime
import UniformTypeIdentifiers
import XCTest

final class ImageImportExportTests: XCTestCase {
    /// BLOCKER-3 regression: the decoder must not force an 8-bit context. A
    /// 16-bit source keeps its bit depth, full resolution, and export bytes.
    func testFullResolutionAndBitDepthSurviveExport() throws {
        let data = try make16BitPNG(width: 32, height: 24)
        let request = ImageImportRequest(
            id: UUID(),
            source: .clipboardData(data, contentType: .png),
            displayName: "deep.png",
            canvasColorSpace: CGColorSpaceCreateDeviceRGB()
        )
        let decoded = try SystemImageDecoder().decode(request)

        let raster = decoded.readyImage
        XCTAssertEqual(raster.width, 32)
        XCTAssertEqual(raster.height, 24)
        XCTAssertEqual(raster.bitsPerComponent, 16, "Source bit depth must not be down-converted to 8-bit")

        let exported = try XCTUnwrap(decoded.image.pngDataPreservingBacking())
        let source = try XCTUnwrap(CGImageSourceCreateWithData(exported as CFData, nil))
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        XCTAssertEqual(properties?[kCGImagePropertyPixelWidth] as? Int, 32)
        XCTAssertEqual(properties?[kCGImagePropertyPixelHeight] as? Int, 24)
        XCTAssertEqual(properties?[kCGImagePropertyDepth] as? Int, 16)
        withExtendedLifetime(decoded) {}
    }

    private func make16BitPNG(width: Int, height: Int) throws -> Data {
        let pixels = width * height
        var bytes = [UInt16](repeating: 0, count: pixels * 4)
        for index in 0..<pixels {
            bytes[index * 4] = UInt16(truncatingIfNeeded: index * 257)
            bytes[index * 4 + 1] = UInt16(truncatingIfNeeded: index * 131)
            bytes[index * 4 + 2] = UInt16(truncatingIfNeeded: index * 97)
            bytes[index * 4 + 3] = UInt16.max
        }
        let rawData = bytes.withUnsafeBytes { Data($0) }
        let provider = try XCTUnwrap(CGDataProvider(data: rawData as CFData))
        let image = try XCTUnwrap(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 16,
            bitsPerPixel: 64,
            bytesPerRow: width * 8,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let destinationData = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            destinationData,
            UTType.png.identifier as CFString,
            1,
            nil
        ))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return destinationData as Data
    }
}
