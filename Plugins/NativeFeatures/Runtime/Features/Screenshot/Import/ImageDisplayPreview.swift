#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
import CoreGraphics
import Foundation

/// A bounded, background-rasterized screen representation. The original is
/// retained separately for lossless export and for undo/redo. The lease counts
/// preview memory against the same process-wide budget as full-size images.
struct ImageDisplayPreview: @unchecked Sendable {
    let image: CGImage
    let memoryLease: ImportMemoryLease

    static func make(
        from original: CGImage,
        request: ImageImportRequest,
        budget: ImportMemoryBudget
    ) throws -> ImageDisplayPreview? {
        let longest = max(original.width, original.height)
        guard longest > 1024 else { return nil }
        let bounds = request.canvasBounds ?? CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let fitted = InsertionGeometry.fittedSize(
            for: CGSize(width: original.width, height: original.height), canvasBounds: bounds
        )
        let target = min(2048, max(CGFloat(request.displayPixelLimit), max(fitted.width, fitted.height) * request.backingScaleFactor))
        let ratio = min(1, target / CGFloat(longest))
        let width = max(1, Int(ceil(CGFloat(original.width) * ratio)))
        let height = max(1, Int(ceil(CGFloat(original.height) * ratio)))
        // Align the stride explicitly so budget accounting includes padding.
        let stride = ((width * 4 + 63) / 64) * 64
        // If the original fits but an extra preview would exceed the budget,
        // keep the ready original rather than rejecting an otherwise valid image.
        guard let lease = try? budget.reserve(stride * height) else { return nil }
        // Keep previews in a named, display-independent RGB profile. Their
        // pixels are converted off-main; originals keep their source profile.
        let previewSpace = CGColorSpace(name: original.colorSpace?.isWideGamutRGB == true
            ? CGColorSpace.displayP3 : CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: stride,
            space: previewSpace,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else { return nil }
        try Task.checkCancellation()
        context.interpolationQuality = .high
        context.draw(original, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { return nil }
        return ImageDisplayPreview(image: image, memoryLease: lease)
    }
}

#endif
