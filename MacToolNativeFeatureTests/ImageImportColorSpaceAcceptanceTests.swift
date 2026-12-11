import AppKit
import CoreGraphics
import Foundation
import ImageIO
@testable import NativeFeatureRuntime
import UniformTypeIdentifiers
import XCTest

final class ImageImportColorSpaceAcceptanceTests: XCTestCase {
    func testWideGamutSourceProfileSurvivesImportAndPNGExport() throws {
        let displayP3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let sRGB = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        // Display P3 green is outside the sRGB gamut. Converting this source to
        // sRGB before export clips it, so the profile assertion catches a real
        // wide-gamut regression rather than a cosmetic metadata difference.
        let pixels: [UInt8] = [0, 255, 0, 255]
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let sourceImage = try XCTUnwrap(CGImage(
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: 4,
            space: displayP3,
            bitmapInfo: CGBitmapInfo(
                rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let encoded = try encodePNG(sourceImage)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(encoded as CFData, nil))
        let decodedSource = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        print("ACCEPTANCE source profile:", decodedSource.colorSpace?.name as Any)

        // This is the pre-PR editor path: NSBitmapImageRep(data:) wrapped in an
        // NSImage, then pngDataPreservingBacking().
        let legacyRep = try XCTUnwrap(NSBitmapImageRep(data: encoded))
        let legacyImage = NSImage(size: NSSize(width: 1, height: 1))
        legacyImage.addRepresentation(legacyRep)
        let legacyCG = try XCTUnwrap(legacyImage.cgImagePreservingBacking())
        let legacyExport = try XCTUnwrap(legacyImage.pngDataPreservingBacking())
        let legacyExportCG = try XCTUnwrap(CGImageSourceCreateImageAtIndex(
            try XCTUnwrap(CGImageSourceCreateWithData(legacyExport as CFData, nil)), 0, nil
        ))
        print("ACCEPTANCE legacy import profile:", legacyCG.colorSpace?.name as Any)
        print("ACCEPTANCE legacy export profile:", legacyExportCG.colorSpace?.name as Any)
        print("ACCEPTANCE legacy export P3 RGBA:", p3RGBA(legacyExportCG, in: displayP3))
        XCTAssertEqual(legacyCG.colorSpace?.name, displayP3.name)
        XCTAssertEqual(legacyExportCG.colorSpace?.name, displayP3.name)

        let imported = try SystemImageDecoder().decode(
            ImageImportRequest(
                id: UUID(),
                source: .clipboardData(encoded, contentType: .png),
                displayName: "p3-green.png",
                canvasColorSpace: sRGB
            )
        )
        let exported = try XCTUnwrap(imported.image.pngDataPreservingBacking())
        let exportCG = try XCTUnwrap(CGImageSourceCreateImageAtIndex(
            try XCTUnwrap(CGImageSourceCreateWithData(exported as CFData, nil)), 0, nil
        ))
        print("ACCEPTANCE new import profile:", imported.readyImage.colorSpace?.name as Any)
        print("ACCEPTANCE new export profile:", exportCG.colorSpace?.name as Any)
        print("ACCEPTANCE new export P3 RGBA:", p3RGBA(exportCG, in: displayP3))
        XCTAssertEqual(
            imported.readyImage.colorSpace?.name,
            displayP3.name,
            "P0 background import must not silently convert a wide-gamut source into the canvas/screen profile"
        )
        XCTAssertEqual(
            exportCG.colorSpace?.name,
            displayP3.name,
            "PNG export must preserve the source wide-gamut profile"
        )
        withExtendedLifetime(imported) {}
    }

    private func p3RGBA(_ image: CGImage, in colorSpace: CGColorSpace) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: 4)
        pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(
                    rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
                )
            ) else { return }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return pixels
    }

    private func encodePNG(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
