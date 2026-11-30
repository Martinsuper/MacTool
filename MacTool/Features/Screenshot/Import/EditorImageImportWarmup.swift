import AppKit
import CoreGraphics
import Foundation
import ImageIO

/// Pays the one-time ImageIO / CoreGraphics / ColorSync initialization of the
/// background import pipeline on a background queue during app startup, instead
/// of on the user's first large-image import. The first decode of a real process
/// otherwise builds framework-wide caches while the main thread is waiting for
/// the editor to become responsive, which shows up as a cold-start main-runloop
/// hitch even though the decode itself is entirely off-main (PASI-158 / AC1).
enum EditorImageImportWarmup {
    // Dispatch once, off the main thread. A synchronous warm-up here would just
    // move the cold-start hitch from the first import to editor construction.
    private static let once: Void = {
        DispatchQueue.global(qos: .userInitiated).async {
            performWarmup()
        }
    }()

    static func warm() {
        _ = once
    }

    /// Decode a tiny in-memory PNG through the exact SystemImageDecoder path a
    /// real import takes: image-source creation, ready-bitmap rasterization and
    /// the transient device-pixel preview draws. It costs microseconds, retains
    /// nothing and only primes framework-global state.
    private static func performWarmup() {
        let side = 8
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        for index in 0..<(side * side) {
            pixels[index * 4] = UInt8(truncatingIfNeeded: index)
            pixels[index * 4 + 1] = UInt8(truncatingIfNeeded: index * 3)
            pixels[index * 4 + 2] = UInt8(truncatingIfNeeded: index * 7)
            pixels[index * 4 + 3] = 255
        }
        let encoded = NSMutableData()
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
              ),
              let destination = CGImageDestinationCreateWithData(
                  encoded, "public.png" as CFString, 1, nil
              )
        else { return }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination), !encoded.isEmpty else { return }

        let request = ImageImportRequest(
            id: UUID(),
            source: .clipboardData(encoded as Data, contentType: .png),
            displayName: nil,
            canvasColorSpace: NSScreen.main?.colorSpace?.cgColorSpace,
            canvasBounds: CGRect(x: 0, y: 0, width: 360, height: 360),
            backingScaleFactor: NSScreen.main?.backingScaleFactor ?? 2
        )
        _ = try? SystemImageDecoder().decode(request)
    }
}
