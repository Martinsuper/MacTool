#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
//  ImageExtensions.swift
//  MacTool
//
//  Adapted from capcap (https://github.com/realskyrin/capcap)
//  Copyright (c) 2026 realskyrin — MIT License

import AppKit
import ImageIO
import UniformTypeIdentifiers

extension NSImage {
    static func imagePreservingPixelDimensions(from data: Data) -> NSImage? {
        if let rep = NSBitmapImageRep(data: data) {
            return imagePreservingPixelDimensions(from: rep)
        }

        guard let source = NSImage(data: data),
              let cgImage = source.cgImagePreservingBacking()
        else {
            return nil
        }

        let rep = NSBitmapImageRep(cgImage: cgImage)
        return imagePreservingPixelDimensions(from: rep)
    }

    private static func imagePreservingPixelDimensions(from rep: NSBitmapImageRep) -> NSImage? {
        let pixelSize = NSSize(width: rep.pixelsWide, height: rep.pixelsHigh)
        guard pixelSize.width > 0, pixelSize.height > 0 else { return nil }
        rep.size = pixelSize
        let image = NSImage(size: pixelSize)
        image.addRepresentation(rep)
        return image
    }

    func tiffDataPreservingBacking() -> Data? {
        bitmapImageRepPreservingBacking()?.tiffRepresentation
    }

    /// Highest-resolution CGImage without resampling to the logical size, so
    /// Retina backing pixels survive round-trips through NSImage.
    func cgImagePreservingBacking() -> CGImage? {
        let highestResolutionBitmapRep = representations
            .compactMap { $0 as? NSBitmapImageRep }
            .filter { $0.pixelsWide > 0 && $0.pixelsHigh > 0 }
            .max { lhs, rhs in
                (lhs.pixelsWide * lhs.pixelsHigh) < (rhs.pixelsWide * rhs.pixelsHigh)
            }
        if let cgImage = highestResolutionBitmapRep?.cgImage {
            return cgImage
        }

        var proposedRect = CGRect(origin: .zero, size: size)
        return cgImage(forProposedRect: &proposedRect, context: nil, hints: nil)
    }

    func bitmapImageRepPreservingBacking() -> NSBitmapImageRep? {
        guard let cgImage = cgImagePreservingBacking() else { return nil }

        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = size
        return rep
    }

    /// PNG bytes whose DPI metadata matches the logical size, so the file
    /// opens at the captured point size instead of the raw pixel count.
    func pngDataPreservingBacking() -> Data? {
        guard let cgImage = cgImagePreservingBacking() else { return nil }

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        var properties: [CFString: Any] = [:]
        if size.width > 0, size.height > 0 {
            properties[kCGImagePropertyDPIWidth] = Double(cgImage.width) * 72.0 / Double(size.width)
            properties[kCGImagePropertyDPIHeight] = Double(cgImage.height) * 72.0 / Double(size.height)
        }

        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

#endif
