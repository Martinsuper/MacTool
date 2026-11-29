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
            return try makeImage(from: data, info: info, lease: lease, displayColorSpace: request.displayColorSpace)

        case .clipboardData(let data, _):
            let source = CGImageSourceCreateWithData(data as CFData, nil)
            let info = Self.pixelInfo(of: source)
            try validate(info: info, encodedBytes: data.count)
            let lease = try budget.reserve(info.byteCount)
            return try makeImage(from: data, info: info, lease: lease, displayColorSpace: request.displayColorSpace)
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
        displayColorSpace: CGColorSpace?
    ) throws -> DecodedImage {
        // AC1: materialize the pixels *here*, on the background decoder.
        // NSBitmapImageRep(data:) keeps the compressed source and decodes PNG
        // lazily at first draw on the main thread (~0.43s for a 6000x6000
        // fixture). A CGContext with explicit bytes fully decodes the bitmap
        // before the image leaves this actor.
        let images = autoreleasepool { Self.makeRenderImages(from: data, displayColorSpace: displayColorSpace) }
        guard let (full, display) = images else { throw ImageImportError.unsupportedFormat }
        try Task.checkCancellation()

        // NSImage(cgImage:size:) wraps the ready bitmap directly. Building it
        // with NSImage(size:) + addRepresentation would make the first
        // NSImage.draw pay a one-time full-size cache conversion on main.
        let image = NSImage(cgImage: full, size: NSSize(width: info.width, height: info.height))
        return DecodedImage(
            image: image,
            pixelSize: CGSize(width: info.width, height: info.height),
            decodedByteCount: lease.bytes,
            memoryLease: lease,
            renderImage: display
        )
    }

    /// Decodes the source into two context-owned bitmaps: a full-resolution
    /// one for the NSImage, and a display-ready one for canvas drawing.
    ///
    /// The display bitmap matters for AC1: drawing a 144 MB CGImage into the
    /// window's ICC color space the first time costs ~100ms even when the
    /// pixels are already decoded. Rendering a bounded-size copy on the
    /// background turns that first main-thread draw into a few milliseconds.
    /// The full-resolution NSImage is kept intact for undo/export.
    private static func makeRenderImages(from data: Data, displayColorSpace: CGColorSpace?) -> (full: CGImage, display: CGImage)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil),
              decoded.width > 0, decoded.height > 0
        else { return nil }

        let width = decoded.width
        let height = decoded.height
        guard let fullContext = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        fullContext.draw(decoded, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let full = fullContext.makeImage() else { return nil }

        let scale = CGFloat.minimum(1, CGFloat(ImportDisplayImage.maxLongSide) / CGFloat(max(width, height)))
        let displayWidth = max(1, Int((CGFloat(width) * scale).rounded()))
        let displayHeight = max(1, Int((CGFloat(height) * scale).rounded()))
        // The canvas draws into the window's ICC color space. Building the
        // display bitmap in that same space removes the ColorSync conversion
        // that otherwise runs on first draw (~91ms before this fix).
        let displaySpace = displayColorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let displayContext = CGContext(
            data: nil,
            width: displayWidth,
            height: displayHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: displaySpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        displayContext.interpolationQuality = .high
        displayContext.draw(full, in: CGRect(x: 0, y: 0, width: displayWidth, height: displayHeight))
        guard let display = displayContext.makeImage() else { return nil }
        return (full, display)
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

/// Canvas annotations are never displayed larger than the editor viewport;
/// capping the render bitmap keeps first-draw work far below the 16ms AC1
/// budget without touching the full-resolution source kept for undo/export.
private enum ImportDisplayImage {
    // A 1536px display bitmap still costs ~14ms for the first cached draw of
    // a large import, which leaves no margin under the 16ms AC1 budget once
    // the 1ms run-loop sampler's phase is included. 1024px keeps the canvas
    // crisp at typical editor sizes while moving the first draw to ~6ms.
    static let maxLongSide = 1024
}
