import AppKit
@testable import NativeFeatureRuntime
import XCTest

final class ImageDisplayPreviewTests: XCTestCase {
    func testPreviewIsBoundedAndOriginalProfileAndResolutionStayIntact() throws {
        let budget = ImportMemoryBudget(limit: 50_000_000)
        do {
            let original = try makeImage()
            let request = ImageImportRequest(
                id: UUID(), source: .clipboardData(Data(), contentType: .png), displayName: nil,
                canvasColorSpace: CGColorSpace(name: CGColorSpace.sRGB),
                canvasBounds: CGRect(x: 0, y: 0, width: 1200, height: 800), backingScaleFactor: 2
            )
            let preview = try XCTUnwrap(ImageDisplayPreview.make(from: original, request: request, budget: budget))
            XCTAssertLessThanOrEqual(max(preview.image.width, preview.image.height), 2048)
            XCTAssertLessThan(preview.image.width, original.width)
            XCTAssertEqual(preview.image.colorSpace?.name, CGColorSpace.displayP3,
                           "Wide-gamut preview uses a standard profile independent of the current monitor")
            XCTAssertEqual(original.colorSpace?.name, CGColorSpace.displayP3)
            XCTAssertEqual(original.width, 3000)
            XCTAssertEqual(budget.currentReservedBytes, preview.image.bytesPerRow * preview.image.height)
            let annotation = ImageAnnotation(
                image: NSImage(cgImage: original, size: NSSize(width: 3000, height: 1800)),
                rect: CGRect(x: 0, y: 0, width: 360, height: 216),
                readyImage: original, displayPreview: preview
            )
            let moved = try XCTUnwrap(annotation.translated(by: CGPoint(x: 1, y: 2)) as? ImageAnnotation)
            XCTAssertTrue(moved.readyImage === original)
            XCTAssertTrue(moved.displayPreview?.image === preview.image)
            XCTAssertEqual(budget.currentReservedBytes, preview.image.bytesPerRow * preview.image.height,
                           "Undo and transform copies share one reservation")
            let exported = try XCTUnwrap(moved.image.pngDataPreservingBacking())
            let decoded = try XCTUnwrap(NSImage(data: exported)?.cgImagePreservingBacking())
            XCTAssertEqual(decoded.width, 3000)
            XCTAssertEqual(decoded.colorSpace?.name, CGColorSpace.displayP3)
        }
        XCTAssertEqual(budget.currentReservedBytes, 0)
    }

    func testPreviewMemoryPressureFallsBackWithoutRejectingOriginal() throws {
        let original = try makeImage()
        let budget = ImportMemoryBudget(limit: 1)
        let request = ImageImportRequest(
            id: UUID(), source: .clipboardData(Data(), contentType: .png), displayName: nil
        )
        XCTAssertNil(try ImageDisplayPreview.make(from: original, request: request, budget: budget))
        XCTAssertEqual(budget.currentReservedBytes, 0)
        XCTAssertEqual(original.width, 3000)
    }

    private func makeImage() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 3000, height: 1800, bitsPerComponent: 8, bytesPerRow: 0,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 3000, height: 1800))
        return try XCTUnwrap(context.makeImage())
    }
}
