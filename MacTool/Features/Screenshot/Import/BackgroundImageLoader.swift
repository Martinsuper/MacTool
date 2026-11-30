import AppKit
import Foundation
import ImageIO

protocol ImageDecoding: Sendable {
    func decode(_ request: ImageImportRequest) throws -> DecodedImage
}

/// The single process-wide decoder. Its `decode` call is synchronous and never
/// awaits inside the actor, so two imports cannot interleave mid-decode.
actor BackgroundImageLoader {
    static let shared = BackgroundImageLoader()

    private let decoder: ImageDecoding

    init(decoder: ImageDecoding = SystemImageDecoder()) {
        self.decoder = decoder
    }

    func decode(_ request: ImageImportRequest) async throws -> DecodedImage {
        try Task.checkCancellation()
        return try decoder.decode(request)
    }
}

final class SystemImageDecoder: ImageDecoding {
    private struct PixelInfo {
        let width: Int
        let height: Int
        let bytesPerPixel: Int

        /// 8-bit RGBA reserves 4 bytes/pixel, 16-bit RGBA reserves 8.
        var bitsPerComponent: Int { bytesPerPixel == 8 ? 16 : 8 }

        var byteCount: Int {
            let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
            guard !overflow else { return Int.max }
            let (bytes, bytesOverflow) = pixels.multipliedReportingOverflow(by: bytesPerPixel)
            return bytesOverflow ? Int.max : bytes
        }
    }

    private let policy: ImportBudgetPolicy
    private let budget: ImportMemoryBudget

    init(policy: ImportBudgetPolicy = .p0, budget: ImportMemoryBudget = .shared) {
        self.policy = policy
        self.budget = budget
    }

    func decode(_ request: ImageImportRequest) throws -> DecodedImage {
        try Task.checkCancellation()
        switch request.source {
        case .fileURL(let url):
            let didStartAccess = url.startAccessingSecurityScopedResource()
            defer {
                if didStartAccess { url.stopAccessingSecurityScopedResource() }
            }
            let source = CGImageSourceCreateWithURL(url as CFURL, nil)
            let info = Self.pixelInfo(of: source)
            let encodedBytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            try validate(info: info, encodedBytes: encodedBytes)
            let lease = try budget.reserve(info.byteCount)
            let data: Data
            do {
                data = try Data(contentsOf: url, options: .mappedIfSafe)
            } catch {
                throw ImageImportError.unreadableSource
            }
            return try makeImage(from: data, info: info, lease: lease, request: request)

        case .clipboardData(let data, _):
            let source = CGImageSourceCreateWithData(data as CFData, nil)
            let info = Self.pixelInfo(of: source)
            try validate(info: info, encodedBytes: data.count)
            let lease = try budget.reserve(info.byteCount)
            return try makeImage(from: data, info: info, lease: lease, request: request)
        }
    }

    private func validate(info: PixelInfo, encodedBytes: Int) throws {
        guard info.width > 0, info.height > 0 else {
            throw ImageImportError.unsupportedFormat
        }
        let pixelCount = info.byteCount / max(1, info.bytesPerPixel)
        guard pixelCount <= policy.maxPixelCount else {
            throw ImageImportError.tooManyPixels(limit: policy.maxPixelCount)
        }
        guard encodedBytes <= policy.maxEncodedBytes else {
            throw ImageImportError.encodedDataTooLarge(limit: policy.maxEncodedBytes)
        }
        guard info.byteCount <= policy.maxDecodedBytes else {
            throw ImageImportError.memoryBudgetExceeded
        }
        guard encodedBytes <= policy.maxWorkingSetBytes - info.byteCount else {
            throw ImageImportError.memoryBudgetExceeded
        }
    }

    private func makeImage(
        from data: Data,
        info: PixelInfo,
        lease: ImportMemoryLease,
        request: ImageImportRequest
    ) throws -> DecodedImage {
        // AC1: materialize the pixels *here*, on the background decoder. A lazy
        // NSBitmapImageRep(data:) defers PNG decoding until the first draw on
        // the main thread (~0.43s for a 6000x6000 fixture). Rasterizing into a
        // context here means the image crossing back to main is already a
        // ready bitmap in the canvas color space: the first draw performs no
        // PNG decode and no ColorSync conversion.
        let ready = autoreleasepool {
            Self.makeReadyCGImage(
                from: data,
                width: info.width,
                height: info.height,
                bitsPerComponent: info.bitsPerComponent,
                canvasColorSpace: request.canvasColorSpace,
                canvasBounds: request.canvasBounds,
                backingScaleFactor: request.backingScaleFactor
            )
        }
        guard let ready else { throw ImageImportError.unsupportedFormat }
        try Task.checkCancellation()

        // NSImage(cgImage:size:) wraps the ready bitmap directly. Building it
        // with NSImage(size:) + addRepresentation would make the first
        // NSImage.draw pay a one-time full-size cache conversion on main.
        let image = NSImage(cgImage: ready, size: NSSize(width: info.width, height: info.height))
        return DecodedImage(
            image: image,
            readyImage: ready,
            pixelSize: CGSize(width: info.width, height: info.height),
            decodedByteCount: lease.bytes,
            memoryLease: lease
        )
    }

    /// Decodes the source into a single, full-resolution, ready-to-draw bitmap.
    ///
    /// P0 keeps exactly one representation: this bitmap is both what the canvas
    /// draws and what undo/export use. It is deliberately *not* downsampled —
    /// a display-sized copy plus a separate full-resolution "original" is the
    /// P2 dual-representation design that PASI-157 v2 excludes from P0.
    ///
    /// - Pixels are materialized here (on the background decoder), so the main
    ///   thread never performs lazy PNG decoding.
    /// - The bitmap keeps the *source* color profile (e.g. Display P3), so undo
    ///   and PNG export retain wide-gamut pixels instead of clipping them to
    ///   the canvas/screen ICC space. Forcing the canvas space here was the
    ///   PASI-158 wide-gamut regression.
    /// - The first-draw cost (backing-store realization, high-quality downscale
    ///   setup and any ColorSync conversion to the canvas space) is absorbed by
    ///   a transient warm-up draw on this background decoder. No second image
    ///   is retained. Core Graphics caches the downscaled pixels keyed by the
    ///   *device-pixel* destination size, so the warm-up must use the same size
    ///   the canvas will use (`fittedPt × backingScale`), not the logical 360pt.
    /// - The source bit depth (8 or 16) and full pixel dimensions are kept, so
    ///   high-bit-depth sources retain their export semantics.
    private static func makeReadyCGImage(
        from data: Data,
        width: Int,
        height: Int,
        bitsPerComponent: Int,
        canvasColorSpace: CGColorSpace?,
        canvasBounds: CGRect?,
        backingScaleFactor: CGFloat
    ) -> CGImage? {
        let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let decoded = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary),
              decoded.width > 0, decoded.height > 0
        else { return nil }

        // Rasterize in the source RGB space to preserve its ICC profile and
        // wide-gamut pixels. Non-RGB sources (grayscale/indexed/CMYK) have no
        // wide gamut to keep and cannot pair with an RGBA bitmap context, so
        // they fall back to the canvas/device RGB space.
        let rasterSpace = Self.rasterColorSpace(for: decoded, fallback: canvasColorSpace)
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: bitsPerComponent,
            bytesPerRow: 0,
            space: rasterSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(decoded, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let ready = context.makeImage() else { return nil }

        // A CGImage materialized off-screen pays a one-time cost on its first
        // real draw: Core Graphics lazily downsamples the full-resolution
        // pixels to the *device-pixel* destination and converts them into the
        // destination ICC space. The cache is keyed by that destination size,
        // so warming at 360 logical pixels while a Retina canvas draws at
        // 360pt × 2 = 720 device pixels leaves a ~90ms hitch on the main thread
        // (the PASI-158 AC1 rejection). Warm the exact sizes the canvas can
        // use — 1x and the captured backing scale — in the canvas color space.
        // These contexts are transient; the only retained object is the single
        // full-resolution bitmap, not a second downsampled display copy (P2).
        let bounds = canvasBounds ?? CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let fitted = InsertionGeometry.fittedSize(
            for: CGSize(width: width, height: height),
            canvasBounds: bounds
        )
        let warmSpace = canvasColorSpace ?? rasterSpace
        var warmedSizes = Set<CGSize>()
        for scale in [CGFloat(1), CGFloat(2), backingScaleFactor] {
            let pixelSize = CGSize(
                width: max(1, Int((fitted.width * scale).rounded())),
                height: max(1, Int((fitted.height * scale).rounded()))
            )
            guard warmedSizes.insert(pixelSize).inserted else { continue }
            guard let warmContext = CGContext(
                data: nil,
                width: Int(pixelSize.width),
                height: Int(pixelSize.height),
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: warmSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { continue }
            warmContext.interpolationQuality = .high
            warmContext.draw(ready, in: CGRect(origin: .zero, size: pixelSize))
        }
        return ready
    }

    /// The color space used to rasterize the full-resolution bitmap. An RGB
    /// source keeps its own profile so wide-gamut pixels survive undo/export;
    /// anything else falls back to the canvas (or device RGB) space.
    private static func rasterColorSpace(for image: CGImage, fallback: CGColorSpace?) -> CGColorSpace {
        if let space = image.colorSpace, space.numberOfComponents == 3 {
            return space
        }
        return fallback ?? CGColorSpaceCreateDeviceRGB()
    }

    private static func pixelInfo(of source: CGImageSource?) -> PixelInfo {
        guard let source,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0
        else {
            return PixelInfo(width: 0, height: 0, bytesPerPixel: 4)
        }
        // Architecture budget: 8-bit sources estimate 4 bytes/pixel,
        // 16-bit and above estimate 8 bytes/pixel.
        let depth = properties[kCGImagePropertyDepth] as? Int ?? 8
        return PixelInfo(width: width, height: height, bytesPerPixel: depth >= 16 ? 8 : 4)
    }
}
