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
            return try makeImage(from: data, info: info, lease: lease, canvasColorSpace: request.canvasColorSpace)

        case .clipboardData(let data, _):
            let source = CGImageSourceCreateWithData(data as CFData, nil)
            let info = Self.pixelInfo(of: source)
            try validate(info: info, encodedBytes: data.count)
            let lease = try budget.reserve(info.byteCount)
            return try makeImage(from: data, info: info, lease: lease, canvasColorSpace: request.canvasColorSpace)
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
        canvasColorSpace: CGColorSpace?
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
                canvasColorSpace: canvasColorSpace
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
    ///   is retained.
    /// - The source bit depth (8 or 16) and full pixel dimensions are kept, so
    ///   high-bit-depth sources retain their export semantics.
    private static func makeReadyCGImage(
        from data: Data,
        width: Int,
        height: Int,
        bitsPerComponent: Int,
        canvasColorSpace: CGColorSpace?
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
        // real draw (~19ms for a 5000x5000 image: backing-store realization
        // plus high-quality downscale setup). Drawing a source-space bitmap
        // into the canvas ICC space also needs a ColorSync conversion (~90ms
        // on a 144MB bitmap). Absorb both here, on the background decoder, by
        // drawing into a small off-screen context in the canvas color space.
        // This warms the *same* full-resolution bitmap — it is not a second,
        // downsampled display representation. The warm context is discarded.
        let warmSide = ImportCanvasWarmup.side
        let warmSpace = canvasColorSpace ?? rasterSpace
        if let warmContext = CGContext(
            data: nil,
            width: Int(warmSide),
            height: Int(warmSide),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: warmSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) {
            warmContext.interpolationQuality = .high
            warmContext.draw(ready, in: CGRect(x: 0, y: 0, width: warmSide, height: warmSide))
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

/// The editor never draws an inserted image larger than this (PASI-157 v2:
/// 360pt fitted insert size). Pre-warming the decoder's ready bitmap at this
/// size moves the one-time CG draw setup off the main thread.
private enum ImportCanvasWarmup {
    static let side: CGFloat = 360
}
