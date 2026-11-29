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
            return try makeImage(from: data, info: info, lease: lease)

        case .clipboardData(let data, _):
            let source = CGImageSourceCreateWithData(data as CFData, nil)
            let info = Self.pixelInfo(of: source)
            try validate(info: info, encodedBytes: data.count)
            let lease = try budget.reserve(info.byteCount)
            return try makeImage(from: data, info: info, lease: lease)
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

    private func makeImage(from data: Data, info: PixelInfo, lease: ImportMemoryLease) throws -> DecodedImage {
        let image = autoreleasepool { NSImage.imagePreservingPixelDimensions(from: data) }
        guard let image else { throw ImageImportError.unsupportedFormat }
        try Task.checkCancellation()
        return DecodedImage(
            image: image,
            pixelSize: CGSize(width: info.width, height: info.height),
            decodedByteCount: lease.bytes,
            memoryLease: lease
        )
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
