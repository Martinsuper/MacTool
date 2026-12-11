#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Initializes image frameworks in the background without blocking app launch
/// or canvas creation. The serial loader awaits readiness off the main actor.
enum EditorImageImportWarmup {
    private static let once = Task.detached(priority: .utility) { performWarmup() }

    static func warm() { _ = once }

    static func waitUntilReady() async { await once.value }

    /// A tiny real PNG. Small enough to cost microseconds, but it goes through
    /// the exact ImageIO reader, CG rasterizer, NSImage wrapper and ColorSync
    /// transform a user import takes.
    private static func makeSmallPNG() -> Data? {
        let side = 64
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        for index in 0..<(side * side) {
            pixels[index * 4] = UInt8(truncatingIfNeeded: index)
            pixels[index * 4 + 1] = UInt8(truncatingIfNeeded: index * 3)
            pixels[index * 4 + 2] = UInt8(truncatingIfNeeded: index * 7)
            pixels[index * 4 + 3] = 255
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cgImage = CGImage(
                  width: side,
                  height: side,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: side * 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              )
        else { return nil }
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            encoded, UTType.png.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return encoded as Data
    }

    private static func performWarmup() {
        autoreleasepool {
            guard let png = makeSmallPNG() else { return }

            // Warm both source paths through the exact SystemImageDecoder used
            // by a real import. The file-URL reader is a different ImageIO path
            // from in-memory data, so exercise both.
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("mactool-import-warmup-\(UUID().uuidString).png")
            defer { try? FileManager.default.removeItem(at: tempURL) }
            try? png.write(to: tempURL, options: .atomic)

            let screenSpace = CGColorSpace(name: CGColorSpace.sRGB)
            let scale: CGFloat = 2
            let sources: [ImageImportSource] = [
                .fileURL(tempURL),
                .clipboardData(png, contentType: .png)
            ]
            var decoded: [DecodedImage] = []
            for source in sources {
                let request = ImageImportRequest(
                    id: UUID(),
                    source: source,
                    displayName: nil,
                    canvasColorSpace: screenSpace,
                    canvasBounds: CGRect(x: 0, y: 0, width: 360, height: 360),
                    backingScaleFactor: scale
                )
                if let image = try? SystemImageDecoder().decode(request) {
                    decoded.append(image)
                }
            }

            // Pay NSImage's first-draw cache conversion and the ColorSync
            // transform setup for the color pairs the canvas can use, into
            // transient off-screen contexts. Core Graphics caches the
            // downscale by device-pixel destination size, so warm both the
            // logical and the backing-scale sizes. Nothing is retained.
            let spaces = [screenSpace, CGColorSpaceCreateDeviceRGB(),
                          CGColorSpace(name: CGColorSpace.sRGB),
                          CGColorSpace(name: CGColorSpace.displayP3)].compactMap { $0 }
            for image in decoded {
                for space in spaces {
                    for pixelSide in [360, Int((360 * scale).rounded())] {
                        guard let context = CGContext(
                            data: nil,
                            width: max(1, pixelSide),
                            height: max(1, pixelSide),
                            bitsPerComponent: 8,
                            bytesPerRow: 0,
                            space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                        ) else { continue }
                        let rect = CGRect(x: 0, y: 0, width: pixelSide, height: pixelSide)
                        context.interpolationQuality = .high
                        context.draw(image.readyImage, in: rect)
                        NSGraphicsContext.saveGraphicsState()
                        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                        image.image.draw(in: rect)
                        NSGraphicsContext.restoreGraphicsState()
                    }
                }
            }
        }
    }
}

#endif
