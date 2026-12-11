#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  Adapted from capcap (https://github.com/realskyrin/capcap) — MIT License
//  Copyright (c) 2026 realskyrin
//  自 PinLauncher.swift 按类型拆分。
import AppKit

// MARK: - Pin Content View (zoomable image with floating controls)

enum PinZoom {
    static let minScale: CGFloat = 0.25
    static let maxScale: CGFloat = 5.0
    static let wheelSensitivity: CGFloat = 0.002
    static let windowAnimationDuration: TimeInterval = 0.22
    static let windowAnimationFrameInterval: TimeInterval = 1.0 / 60.0
    static let interactivePreviewMaxPixelDimension = 1280
    static let interactivePreviewEndDelay: TimeInterval = 0.1
    static let toolbarAnimationDuration: TimeInterval = 0.16
    static let toolbarHoverDuration: TimeInterval = 2.0
}

enum PinImageLayout {
    static let fullNormalizedContentRect = NSRect(x: 0, y: 0, width: 1, height: 1)

    private static let contentAnalysisMaxPixelDimension = 1024
    private static let contentAlphaThreshold: UInt8 = 250
    private static let requiredOpaqueCoverage = 0.5

    static func scaledSize(baseSize: NSSize, scale: CGFloat) -> NSSize {
        guard baseSize.width > 0, baseSize.height > 0, scale > 0 else { return .zero }
        return NSSize(
            width: baseSize.width * scale,
            height: baseSize.height * scale
        )
    }

    static func resizedFrame(
        from currentFrame: NSRect,
        to targetSize: NSSize,
        focusing unitPoint: NSPoint? = nil
    ) -> NSRect {
        guard let unitPoint else {
            return NSRect(
                x: currentFrame.minX,
                y: currentFrame.maxY - targetSize.height,
                width: targetSize.width,
                height: targetSize.height
            )
        }

        let focus = NSPoint(
            x: min(max(unitPoint.x, 0), 1),
            y: min(max(unitPoint.y, 0), 1)
        )
        let screenPoint = NSPoint(
            x: currentFrame.minX + focus.x * currentFrame.width,
            y: currentFrame.minY + focus.y * currentFrame.height
        )
        return NSRect(
            x: screenPoint.x - focus.x * targetSize.width,
            y: screenPoint.y - focus.y * targetSize.height,
            width: targetSize.width,
            height: targetSize.height
        )
    }

    /// Finds the mostly opaque rectangular body of an image while ignoring
    /// transparent padding and soft screenshot shadows around its edges.
    /// The returned rect uses AppKit's bottom-left coordinate system.
    static func normalizedContentRect(for source: CGImage) -> NSRect {
        switch source.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return fullNormalizedContentRect
        default:
            break
        }

        let longestEdge = max(source.width, source.height)
        guard longestEdge > 0 else { return fullNormalizedContentRect }

        let analysisScale = min(
            1,
            CGFloat(contentAnalysisMaxPixelDimension) / CGFloat(longestEdge)
        )
        let width = max(1, Int((CGFloat(source.width) * analysisScale).rounded()))
        let height = max(1, Int((CGFloat(source.height) * analysisScale).rounded()))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)

        let didDraw = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return false
            }

            context.interpolationQuality = .medium
            context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard didDraw else { return fullNormalizedContentRect }

        var opaquePixelsByColumn = [Int](repeating: 0, count: width)
        var opaquePixelsByRow = [Int](repeating: 0, count: height)
        for y in 0..<height {
            for x in 0..<width {
                let alpha = pixels[(y * width + x) * 4 + 3]
                guard alpha >= contentAlphaThreshold else { continue }
                opaquePixelsByColumn[x] += 1
                opaquePixelsByRow[y] += 1
            }
        }

        // A screenshot body spans most of both axes; isolated opaque artwork
        // does not. This keeps transparent images from producing a misleading
        // toolbar anchor while reliably excluding rectangular window shadows.
        let requiredColumnCoverage = max(1, Int(ceil(CGFloat(height) * requiredOpaqueCoverage)))
        let requiredRowCoverage = max(1, Int(ceil(CGFloat(width) * requiredOpaqueCoverage)))
        guard let left = opaquePixelsByColumn.firstIndex(where: { $0 >= requiredColumnCoverage }),
              let right = opaquePixelsByColumn.lastIndex(where: { $0 >= requiredColumnCoverage }),
              let top = opaquePixelsByRow.firstIndex(where: { $0 >= requiredRowCoverage }),
              let bottom = opaquePixelsByRow.lastIndex(where: { $0 >= requiredRowCoverage })
        else {
            return fullNormalizedContentRect
        }

        return NSRect(
            x: CGFloat(left) / CGFloat(width),
            y: CGFloat(height - bottom - 1) / CGFloat(height),
            width: CGFloat(right - left + 1) / CGFloat(width),
            height: CGFloat(bottom - top + 1) / CGFloat(height)
        )
    }

    static func contentRect(
        in bounds: NSRect,
        normalizedContentRect: NSRect
    ) -> NSRect {
        let normalized = normalizedContentRect.standardized
            .intersection(fullNormalizedContentRect)
        guard !normalized.isNull, normalized.width > 0, normalized.height > 0 else {
            return bounds
        }

        return NSRect(
            x: bounds.minX + normalized.minX * bounds.width,
            y: bounds.minY + normalized.minY * bounds.height,
            width: normalized.width * bounds.width,
            height: normalized.height * bounds.height
        )
    }

    static func toolbarFrame(
        in bounds: NSRect,
        preferredSize: NSSize,
        inset: CGFloat = 8
    ) -> NSRect {
        let width = min(preferredSize.width, bounds.width)
        let height = min(preferredSize.height, bounds.height)
        let x = bounds.width >= width + inset * 2 ? bounds.minX + inset : bounds.minX
        let yInset = bounds.height >= height + inset * 2 ? inset : 0
        return NSRect(
            x: x,
            y: max(bounds.minY, bounds.maxY - height - yInset),
            width: width,
            height: height
        )
    }
}

struct PinImageDragPayload {
    let pasteboardItem: NSPasteboardItem
    let temporaryFileURL: URL

    private static let defaultTemporaryDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("capcap-pin-drag", isDirectory: true)

    static func make(
        from image: NSImage,
        in directory: URL = defaultTemporaryDirectory
    ) -> PinImageDragPayload? {
        guard let pngData = image.pngDataPreservingBacking() else { return nil }

        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            let fileURL = directory.appendingPathComponent(
                "capcap-pin-\(UUID().uuidString).png",
                isDirectory: false
            )
            try pngData.write(to: fileURL, options: .atomic)

            let pasteboardItem = NSPasteboardItem()
            pasteboardItem.setString(fileURL.absoluteString, forType: .fileURL)
            pasteboardItem.setData(pngData, forType: .png)
            if let tiffData = image.tiffDataPreservingBacking() {
                pasteboardItem.setData(tiffData, forType: .tiff)
            }
            return PinImageDragPayload(
                pasteboardItem: pasteboardItem,
                temporaryFileURL: fileURL
            )
        } catch {
            return nil
        }
    }

    static func removeTemporaryFile(
        at fileURL: URL,
        after delay: TimeInterval = 600
    ) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }
}

/// Builds a small bitmap once so continuous zoom redraws do not repeatedly
/// resample the full-resolution source image on the main thread.
enum PinInteractivePreviewRenderer {
    private static let queue = DispatchQueue(
        label: "capcap.pin.interactive-preview",
        qos: .userInitiated
    )

    static func makePreview(
        from source: CGImage,
        completion: @escaping (CGImage?) -> Void
    ) {
        let boxedCompletion = CallbackBox(call: completion)
        let longestEdge = max(source.width, source.height)
        guard longestEdge > PinZoom.interactivePreviewMaxPixelDimension else {
            completion(source)
            return
        }

        let scale = CGFloat(PinZoom.interactivePreviewMaxPixelDimension) / CGFloat(longestEdge)
        let width = max(1, Int((CGFloat(source.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(source.height) * scale).rounded()))

        queue.async {
            let colorSpace = previewColorSpace(for: source)
            guard let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                DispatchQueue.main.async { boxedCompletion.call(nil) }
                return
            }

            context.interpolationQuality = .low
            context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
            let preview = context.makeImage()
            DispatchQueue.main.async { boxedCompletion.call(preview) }
        }
    }

    private static func previewColorSpace(for source: CGImage) -> CGColorSpace {
        guard let sourceColorSpace = source.colorSpace,
              sourceColorSpace.model == .rgb
        else {
            return CGColorSpaceCreateDeviceRGB()
        }

        guard CGColorSpaceUsesExtendedRange(sourceColorSpace) else {
            return sourceColorSpace
        }

        if sourceColorSpace.name == CGColorSpace.extendedDisplayP3 ||
           sourceColorSpace.name == CGColorSpace.extendedLinearDisplayP3 {
            return CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        }
        return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }
}

#endif
