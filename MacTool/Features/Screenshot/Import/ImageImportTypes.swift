import AppKit
import Foundation
import UniformTypeIdentifiers

/// A trigger-time reference to an image. The background pipeline never reads
/// the pasteboard again and never resolves a second file URL.
enum ImageImportSource: Sendable {
    case fileURL(URL)
    case clipboardData(Data, contentType: UTType)

    var kind: String {
        switch self {
        case .fileURL: return "file"
        case .clipboardData: return "clipboard"
        }
    }
}

/// The trigger-time request. Geometry and color-space values are captured on
/// the calling (main) thread via default arguments. The decoder uses them for
/// its background raster-cache warm-up: Core Graphics caches a downscaled
/// image by the *device-pixel* destination size, so warming at the wrong size
/// leaves the real first draw on the main thread (PASI-158 / AC1). The retained
/// bitmap itself stays full-resolution in the source profile for undo/export.
struct ImageImportRequest: @unchecked Sendable {
    let id: UUID
    let source: ImageImportSource
    let displayName: String?
    let canvasColorSpace: CGColorSpace?
    /// Canvas bounds at trigger time, used to derive the fitted insert size.
    let canvasBounds: CGRect?
    /// Backing scale of the screen the editor is on. The canvas draws the
    /// fitted image at `insertSize × backingScaleFactor` device pixels.
    let backingScaleFactor: CGFloat

    init(
        id: UUID,
        source: ImageImportSource,
        displayName: String?,
        canvasColorSpace: CGColorSpace? = NSScreen.main?.colorSpace?.cgColorSpace,
        canvasBounds: CGRect? = nil,
        backingScaleFactor: CGFloat = NSScreen.main?.backingScaleFactor ?? 2
    ) {
        self.id = id
        self.source = source
        self.displayName = displayName
        self.canvasColorSpace = canvasColorSpace
        self.canvasBounds = canvasBounds
        self.backingScaleFactor = backingScaleFactor
    }
}

/// The NSImage is immutable after the decoder returns it: no representation is
/// added or removed on the background side, and all drawing happens on main.
/// It wraps a single full-resolution, background-rasterized bitmap in the
/// source color space — the same bitmap is used for drawing and for export, and
/// its profile/pixels are preserved for wide-gamut sources. There is no
/// separate display-sized copy (that dual representation is P2 and excluded
/// from P0 by PASI-157 v2).
struct DecodedImage: @unchecked Sendable {
    let image: NSImage
    /// The exact full-resolution bitmap `image` wraps. Held so the canvas can
    /// draw it directly without paying NSImage's one-time first-draw cache
    /// conversion on the main thread. This is the single P0 representation —
    /// not a display-sized copy alongside a separate original (P2).
    let readyImage: CGImage
    let pixelSize: CGSize
    let decodedByteCount: Int
    let memoryLease: ImportMemoryLease
}

enum ImageImportError: Error, Equatable {
    case cancelled
    case noImage
    case unsupportedFormat
    case unreadableSource
    case tooManyPixels(limit: Int)
    case encodedDataTooLarge(limit: Int)
    case memoryBudgetExceeded
    case placementInvalidated
}

struct ImportBudgetPolicy: Sendable {
    let maxPixelCount: Int
    let maxEncodedBytes: Int
    let maxDecodedBytes: Int
    let maxWorkingSetBytes: Int
    let maxRetainedDecodedBytes: Int

    init(
        maxPixelCount: Int = 50_000_000,
        maxEncodedBytes: Int = 128 * 1024 * 1024,
        maxDecodedBytes: Int = 200 * 1024 * 1024,
        maxWorkingSetBytes: Int = 384 * 1024 * 1024,
        maxRetainedDecodedBytes: Int = 1280 * 1024 * 1024
    ) {
        self.maxPixelCount = maxPixelCount
        self.maxEncodedBytes = maxEncodedBytes
        self.maxDecodedBytes = maxDecodedBytes
        self.maxWorkingSetBytes = maxWorkingSetBytes
        self.maxRetainedDecodedBytes = maxRetainedDecodedBytes
    }

    static let p0 = ImportBudgetPolicy()
}

/// Process-wide reservation of decoded-image bytes. Undo snapshots share the
/// same lease, so they never double-count a picture.
final class ImportMemoryBudget: @unchecked Sendable {
    static let shared = ImportMemoryBudget()

    private let lock = NSLock()
    private var reservedBytes = 0
    let limit: Int

    init(limit: Int = ImportBudgetPolicy.p0.maxRetainedDecodedBytes) {
        self.limit = limit
    }

    var currentReservedBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return reservedBytes
    }

    func reserve(_ bytes: Int) throws -> ImportMemoryLease {
        lock.lock()
        defer { lock.unlock() }
        guard bytes > 0, reservedBytes <= limit - bytes else {
            throw ImageImportError.memoryBudgetExceeded
        }
        reservedBytes += bytes
        return ImportMemoryLease(budget: self, bytes: bytes)
    }

    fileprivate func release(_ bytes: Int) {
        lock.lock()
        reservedBytes = max(0, reservedBytes - bytes)
        lock.unlock()
    }
}

final class ImportMemoryLease: @unchecked Sendable {
    private let budget: ImportMemoryBudget
    let bytes: Int

    init(budget: ImportMemoryBudget, bytes: Int) {
        self.budget = budget
        self.bytes = bytes
    }

    deinit { budget.release(bytes) }
}

/// Captured on the main actor at trigger time. The anchor is in document
/// coordinates, so scrolling and zooming cannot move the insertion point.
struct EditorInsertionPlacement: Sendable {
    enum Anchor: Sendable {
        case point(CGPoint)
        case center
    }

    let anchor: Anchor
    let canvasBounds: CGRect
    let imageRotation: CGFloat
    let geometryVersion: UUID
}

/// Single filename presentation rule shared by editor and Finder messages.
enum ImageImportDisplayName {
    static func truncated(_ name: String) -> String {
        let bridge = name as NSString
        guard bridge.length > 20 else { return name }
        let ext = bridge.pathExtension
        let base = bridge.deletingPathExtension
        let prefix = String(base.prefix(12))
        return ext.isEmpty ? prefix + "…" : "\(prefix)…\(ext)"
    }
}
