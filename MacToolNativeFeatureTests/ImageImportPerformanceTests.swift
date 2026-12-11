import AppKit
import CoreGraphics
import Foundation
import ImageIO
@testable import NativeFeatureRuntime
import UniformTypeIdentifiers
import XCTest

final class ImageImportPerformanceTests: XCTestCase {
    /// Background initialization completes without retaining image leases;
    /// subsequent calls are idempotent and never join on the main thread.
    func testLaunchWarmupIsIdempotentAndLeavesNoLease() async {
        await EditorImageImportWarmup.waitUntilReady()
        let baseline = ImportMemoryBudget.shared.currentReservedBytes
        EditorImageImportWarmup.warm()
        await EditorImageImportWarmup.waitUntilReady()
        XCTAssertEqual(ImportMemoryBudget.shared.currentReservedBytes, baseline)
    }

    /// AC1 regression on a spec-sized fixture (5000x5000). The background
    /// decoder fully rasterizes the bitmap and absorbs the one-time CG draw
    /// setup, so every main-thread draw of the ready bitmap — including the
    /// first — stays well under the 16ms hitch budget (PASI-158 / PASI-157 v2).
    func testLargeImageFirstDrawStaysWithinAC1Budget() throws {
        let width = 5000
        let height = 5000
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for index in 0..<(width * height) {
            bytes[index * 4] = UInt8(truncatingIfNeeded: index & 0xff)
            bytes[index * 4 + 1] = UInt8(truncatingIfNeeded: (index >> 4) & 0xff)
            bytes[index * 4 + 2] = UInt8(truncatingIfNeeded: (index >> 8) & 0xff)
            bytes[index * 4 + 3] = 255
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        let cgImage = try XCTUnwrap(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let encoded = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            encoded,
            UTType.png.identifier as CFString,
            1,
            nil
        ))
        CGImageDestinationAddImage(destination, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let decoded = try SystemImageDecoder().decode(
            ImageImportRequest(
                id: UUID(),
                source: .clipboardData(encoded as Data, contentType: .png),
                displayName: "large-5000.png",
                canvasColorSpace: CGColorSpaceCreateDeviceRGB()
            )
        )
        XCTAssertEqual(decoded.readyImage.width, width)
        XCTAssertEqual(decoded.readyImage.height, height, "The original bitmap must stay full-resolution")

        let annotation = ImageAnnotation(
            image: decoded.image,
            rect: CGRect(x: 0, y: 0, width: 360, height: 360),
            memoryLease: decoded.memoryLease,
            readyImage: decoded.readyImage
        )
        var samples: [Double] = []
        var retinaSamples: [Double] = []
        for _ in 0..<10 {
            let context = try XCTUnwrap(makeDrawContext(side: 360, scale: 1))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            let start = CFAbsoluteTimeGetCurrent()
            annotation.draw(in: context, bounds: CGRect(x: 0, y: 0, width: 360, height: 360))
            samples.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
            NSGraphicsContext.restoreGraphicsState()

            // The real canvas draws into a backing store at the screen's
            // backing scale (2x on Retina). Core Graphics caches the downscale
            // by device-pixel size, so a 360px warm-up alone still produces a
            // ~90ms first draw at 720px — the PASI-158 AC1 rejection.
            let retina = try XCTUnwrap(makeDrawContext(side: 360, scale: 2))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: retina, flipped: false)
            let retinaStart = CFAbsoluteTimeGetCurrent()
            annotation.draw(in: retina, bounds: CGRect(x: 0, y: 0, width: 360, height: 360))
            retinaSamples.append((CFAbsoluteTimeGetCurrent() - retinaStart) * 1000)
            NSGraphicsContext.restoreGraphicsState()
        }
        let maxMs = samples.max() ?? .infinity
        XCTAssertLessThan(maxMs, 16, "Max first-draw hitch \(maxMs)ms exceeds the 16ms AC1 budget")
        let maxRetinaMs = retinaSamples.max() ?? .infinity
        XCTAssertLessThan(maxRetinaMs, 16, "Retina first-draw hitch \(maxRetinaMs)ms exceeds the 16ms AC1 budget")
        withExtendedLifetime(decoded) {}
    }

    /// AC1 for a wide-gamut source on an sRGB canvas: the bitmap keeps the P3
    /// profile for export, while the background warm-up absorbs the first-draw
    /// ColorSync conversion so the main thread still stays under 16ms.
    func testWideGamutFirstDrawStaysWithinAC1Budget() throws {
        let width = 5000
        let height = 5000
        let displayP3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let sRGB = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for index in 0..<(width * height) {
            bytes[index * 4] = UInt8(truncatingIfNeeded: index & 0xff)
            bytes[index * 4 + 1] = UInt8(truncatingIfNeeded: (index >> 4) & 0xff)
            bytes[index * 4 + 2] = UInt8(truncatingIfNeeded: (index >> 8) & 0xff)
            bytes[index * 4 + 3] = 255
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        let cgImage = try XCTUnwrap(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: displayP3,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let encoded = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            encoded,
            UTType.png.identifier as CFString,
            1,
            nil
        ))
        CGImageDestinationAddImage(destination, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let decoded = try SystemImageDecoder().decode(
            ImageImportRequest(
                id: UUID(),
                source: .clipboardData(encoded as Data, contentType: .png),
                displayName: "large-p3.png",
                canvasColorSpace: sRGB
            )
        )
        XCTAssertEqual(decoded.readyImage.colorSpace?.name, displayP3.name)

        let annotation = ImageAnnotation(
            image: decoded.image,
            rect: CGRect(x: 0, y: 0, width: 360, height: 360),
            memoryLease: decoded.memoryLease,
            readyImage: decoded.readyImage
        )
        var samples: [Double] = []
        var retinaSamples: [Double] = []
        for _ in 0..<10 {
            let context = try XCTUnwrap(makeDrawContext(side: 360, scale: 1, space: sRGB))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            let start = CFAbsoluteTimeGetCurrent()
            annotation.draw(in: context, bounds: CGRect(x: 0, y: 0, width: 360, height: 360))
            samples.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
            NSGraphicsContext.restoreGraphicsState()

            let retina = try XCTUnwrap(makeDrawContext(side: 360, scale: 2, space: sRGB))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: retina, flipped: false)
            let retinaStart = CFAbsoluteTimeGetCurrent()
            annotation.draw(in: retina, bounds: CGRect(x: 0, y: 0, width: 360, height: 360))
            retinaSamples.append((CFAbsoluteTimeGetCurrent() - retinaStart) * 1000)
            NSGraphicsContext.restoreGraphicsState()
        }
        let maxMs = samples.max() ?? .infinity
        XCTAssertLessThan(maxMs, 16, "Wide-gamut first draw \(maxMs)ms exceeds the 16ms AC1 budget")
        let maxRetinaMs = retinaSamples.max() ?? .infinity
        XCTAssertLessThan(maxRetinaMs, 16, "Wide-gamut Retina first draw \(maxRetinaMs)ms exceeds the 16ms AC1 budget")
        withExtendedLifetime(decoded) {}
    }

    private func makeDrawContext(
        side: Int,
        scale: Int = 1,
        space: CGColorSpace = CGColorSpaceCreateDeviceRGB()
    ) -> CGContext? {
        guard let context = CGContext(
            data: nil,
            width: side * scale,
            height: side * scale,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        return context
    }
}
