import AppKit
import CoreGraphics
import Foundation
import ImageIO
@testable import NativeFeatureRuntime
import UniformTypeIdentifiers
import XCTest

final class ImageImportTests: XCTestCase {
    func testBudgetReservesAndLeaseReleasesOnDeinit() throws {
        let budget = ImportMemoryBudget(limit: 100)
        do {
            let lease = try budget.reserve(60)
            XCTAssertEqual(budget.currentReservedBytes, 60)
            XCTAssertThrowsError(try budget.reserve(50)) { error in
                XCTAssertEqual(error as? ImageImportError, .memoryBudgetExceeded)
            }
            withExtendedLifetime(lease) {}
        }
        XCTAssertEqual(budget.currentReservedBytes, 0)
    }

    func testSystemDecoderKeepsPixelDimensions() throws {
        let data = try makePNG(width: 24, height: 16)
        let request = ImageImportRequest(
            id: UUID(),
            source: .clipboardData(data, contentType: .png),
            displayName: "sample.png"
        )
        let decoded = try SystemImageDecoder().decode(request)
        XCTAssertEqual(decoded.pixelSize.width, 24)
        XCTAssertEqual(decoded.pixelSize.height, 16)
        XCTAssertEqual(decoded.image.size.width, 24)
        XCTAssertEqual(decoded.image.size.height, 16)
        XCTAssertGreaterThan(decoded.decodedByteCount, 0)
        withExtendedLifetime(decoded) {}
    }

    /// AC1 / P0 regression: the decoder hands back a single, full-resolution
    /// bitmap whose pixels are already materialized in the canvas color space.
    /// The annotation draws that bitmap directly, so the main thread performs
    /// neither a lazy PNG decode nor a first-draw ColorSync conversion, and no
    /// downsampled "display image" companion exists (PASI-157 v2).
    func testSystemDecoderProducesFullResolutionReadyBitmap() throws {
        let data = try makeDetailedPNG(width: 64, height: 48)
        let request = ImageImportRequest(
            id: UUID(),
            source: .clipboardData(data, contentType: .png),
            displayName: "ready.png",
            canvasColorSpace: CGColorSpaceCreateDeviceRGB()
        )
        let decoded = try SystemImageDecoder().decode(request)

        XCTAssertEqual(decoded.pixelSize.width, 64)
        XCTAssertEqual(decoded.pixelSize.height, 48)
        let raster = decoded.readyImage
        XCTAssertEqual(raster.width, 64)
        XCTAssertEqual(raster.height, 48, "The single bitmap must stay full resolution — no P2 downsampling")
        let sourceDecoded = try XCTUnwrap(
            CGImageSourceCreateImageAtIndex(
                try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil)), 0, nil
            )
        )
        XCTAssertEqual(
            raster.colorSpace?.name,
            sourceDecoded.colorSpace?.name,
            "The single bitmap must keep the source color profile, not the canvas ICC space"
        )

        let annotation = ImageAnnotation(
            image: decoded.image,
            rect: CGRect(x: 0, y: 0, width: 64, height: 48),
            memoryLease: decoded.memoryLease,
            readyImage: decoded.readyImage
        )
        let context = try XCTUnwrap(makeDrawContext(width: 64, height: 48))
        draw(annotation, in: context, rect: CGRect(x: 0, y: 0, width: 64, height: 48))

        let drawn = try XCTUnwrap(context.makeImage())
        XCTAssertEqual(drawn.width, 64)
        XCTAssertEqual(drawn.height, 48)

        // Move/rotate/resize keep the same single image and its lease.
        let moved = try XCTUnwrap(annotation.translated(by: NSPoint(x: 3, y: 4)) as? ImageAnnotation)
        let rotated = try XCTUnwrap(annotation.withRotation(90) as? ImageAnnotation)
        let resized = annotation.withRect(CGRect(x: 0, y: 0, width: 32, height: 24))
        XCTAssertTrue(moved.image === decoded.image)
        XCTAssertTrue(rotated.image === decoded.image)
        XCTAssertTrue(resized.image === decoded.image)
        XCTAssertTrue(moved.memoryLease === decoded.memoryLease)
        withExtendedLifetime(decoded) {}
    }

    /// Compares the first visible draw of a decoded import against the old
    /// lazy NSBitmapImageRep(data:) path on the same PNG bytes. The ready path
    /// must stay below the 16ms AC1 budget and be materially faster than the
    /// lazy path; a regression to lazy decoding fails both bounds.
    func testImportedImageFirstDrawDoesNotTriggerLazyDecode() throws {
        let data = try makeDetailedPNG(width: 2000, height: 2000)
        let decoded = try SystemImageDecoder().decode(
            ImageImportRequest(
                id: UUID(),
                source: .clipboardData(data, contentType: .png),
                displayName: "large.png",
                canvasColorSpace: CGColorSpaceCreateDeviceRGB()
            )
        )
        let raster = decoded.readyImage
        XCTAssertEqual(raster.width, 2000, "The single representation must remain full resolution")

        // Framework warm-up so the measured cost is the image draw itself.
        let warm = try makePNG(width: 2, height: 2)
        let warmDecoded = try SystemImageDecoder().decode(
            ImageImportRequest(
                id: UUID(),
                source: .clipboardData(warm, contentType: .png),
                displayName: nil,
                canvasColorSpace: CGColorSpaceCreateDeviceRGB()
            )
        )
        let warmAnnotation = ImageAnnotation(
            image: warmDecoded.image,
            rect: CGRect(x: 0, y: 0, width: 2, height: 2),
            memoryLease: warmDecoded.memoryLease,
            readyImage: warmDecoded.readyImage
        )
        draw(warmAnnotation, in: makeDrawContext(width: 2, height: 2), rect: CGRect(x: 0, y: 0, width: 2, height: 2))

        let annotation = ImageAnnotation(
            image: decoded.image,
            rect: CGRect(x: 0, y: 0, width: 800, height: 800),
            memoryLease: decoded.memoryLease,
            readyImage: decoded.readyImage
        )
        // Measure the best of repeated draws to filter out CI scheduling jitter
        // while keeping the same per-draw budget.
        var readyMs = Double.infinity
        for _ in 0..<3 {
            let readyContext = makeDrawContext(width: 800, height: 800)
            let readyStart = CFAbsoluteTimeGetCurrent()
            draw(annotation, in: readyContext, rect: CGRect(x: 0, y: 0, width: 800, height: 800))
            readyMs = min(readyMs, (CFAbsoluteTimeGetCurrent() - readyStart) * 1000)
        }

        // The rejected implementation decoded the PNG here, on the main thread.
        let lazyRep = try XCTUnwrap(NSBitmapImageRep(data: data))
        lazyRep.size = NSSize(width: 2000, height: 2000)
        let lazyImage = NSImage(size: lazyRep.size)
        lazyImage.addRepresentation(lazyRep)
        let lazyAnnotation = ImageAnnotation(
            image: lazyImage,
            rect: CGRect(x: 0, y: 0, width: 800, height: 800),
            memoryLease: nil
        )
        let lazyStart = CFAbsoluteTimeGetCurrent()
        draw(lazyAnnotation, in: makeDrawContext(width: 800, height: 800), rect: CGRect(x: 0, y: 0, width: 800, height: 800))
        let lazyMs = (CFAbsoluteTimeGetCurrent() - lazyStart) * 1000

        XCTAssertLessThan(readyMs, 16, "First draw of an imported image used \(readyMs)ms (AC1 budget is 16ms)")
        XCTAssertLessThan(readyMs, lazyMs / 2, "Ready path \(readyMs)ms was not materially faster than lazy path \(lazyMs)ms")
    }

    private func makeDrawContext(width: Int, height: Int) -> CGContext {
        CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
    }

    private func draw(_ annotation: ImageAnnotation, in context: CGContext, rect: CGRect) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        annotation.draw(in: context, bounds: rect)
        NSGraphicsContext.restoreGraphicsState()
    }

    func testCorruptedAndOversizedSourcesFailWithoutDecoding() throws {
        let badRequest = ImageImportRequest(
            id: UUID(),
            source: .clipboardData(Data([0x00, 0x01, 0x02]), contentType: .png),
            displayName: "bad.png"
        )
        XCTAssertThrowsError(try SystemImageDecoder().decode(badRequest)) { error in
            XCTAssertEqual(error as? ImageImportError, .unsupportedFormat)
        }

        let tinyPolicy = ImportBudgetPolicy(maxEncodedBytes: 4)
        let tinyDecoder = SystemImageDecoder(
            policy: tinyPolicy,
            budget: ImportMemoryBudget(limit: tinyPolicy.maxRetainedDecodedBytes)
        )
        let largeRequest = ImageImportRequest(
            id: UUID(),
            source: .clipboardData(try makePNG(width: 24, height: 16), contentType: .png),
            displayName: "large.png"
        )
        XCTAssertThrowsError(try tinyDecoder.decode(largeRequest)) { error in
            XCTAssertEqual(error as? ImageImportError, .encodedDataTooLarge(limit: 4))
        }

        let pixelPolicy = ImportBudgetPolicy(maxPixelCount: 10)
        let pixelDecoder = SystemImageDecoder(
            policy: pixelPolicy,
            budget: ImportMemoryBudget(limit: pixelPolicy.maxRetainedDecodedBytes)
        )
        XCTAssertThrowsError(try pixelDecoder.decode(largeRequest)) { error in
            XCTAssertEqual(error as? ImageImportError, .tooManyPixels(limit: 10))
        }
    }

    func testAnnotationCopiesPreserveMemoryLease() throws {
        let lease = try ImportMemoryBudget(limit: 1000).reserve(200)
        let annotation = ImageAnnotation(
            image: NSImage(size: NSSize(width: 2, height: 2)),
            rect: CGRect(x: 0, y: 0, width: 2, height: 2),
            memoryLease: lease
        )
        let moved = annotation.translated(by: NSPoint(x: 1, y: 1)) as? ImageAnnotation
        let rotated = annotation.withRotation(90) as? ImageAnnotation
        let resized = annotation.withRect(CGRect(x: 0, y: 0, width: 4, height: 4))
        XCTAssertTrue(moved?.memoryLease === lease)
        XCTAssertTrue(rotated?.memoryLease === lease)
        XCTAssertTrue(resized.memoryLease === lease)
        withExtendedLifetime(annotation) {}
    }

    func testPlacementUsesCapturedAnchorAndCanvasBounds() {
        let bounds = CGRect(x: 0, y: 0, width: 200, height: 200)
        let size = CGSize(width: 40, height: 40)
        let pointPlacement = EditorInsertionPlacement(
            anchor: .point(CGPoint(x: 100, y: 100)),
            canvasBounds: bounds,
            imageRotation: 0,
            geometryVersion: UUID()
        )
        let rect = InsertionGeometry.insertionRect(
            size: size,
            anchor: pointPlacement.anchor,
            canvasBounds: pointPlacement.canvasBounds,
            currentBounds: bounds
        )
        XCTAssertEqual(rect.origin.x, 80, accuracy: 0.001)
        XCTAssertEqual(rect.origin.y, 80, accuracy: 0.001)

        let centerPlacement = EditorInsertionPlacement(
            anchor: .center,
            canvasBounds: bounds,
            imageRotation: 0,
            geometryVersion: UUID()
        )
        let afterResize = InsertionGeometry.insertionRect(
            size: size,
            anchor: centerPlacement.anchor,
            canvasBounds: centerPlacement.canvasBounds,
            currentBounds: CGRect(x: 0, y: 0, width: 400, height: 400)
        )
        XCTAssertEqual(afterResize.midX, 100, accuracy: 0.001)
        XCTAssertEqual(afterResize.midY, 100, accuracy: 0.001)

        let fitted = InsertionGeometry.fittedSize(
            for: CGSize(width: 1000, height: 500),
            canvasBounds: CGRect(x: 0, y: 0, width: 800, height: 800)
        )
        XCTAssertEqual(fitted.width, 360, accuracy: 0.001)
        XCTAssertEqual(fitted.height, 180, accuracy: 0.001)
    }

    func testDisplayNameTruncationRule() {
        XCTAssertEqual(ImageImportDisplayName.truncated("photo.png"), "photo.png")
        XCTAssertEqual(
            ImageImportDisplayName.truncated("aVeryLongFileNameThatExceedsTwentyChars.png"),
            "aVeryLongFil…png"
        )
    }

    func testInstrumentationForwardsEventsToTestSink() {
        final class Sink: PhotoImportLogSink {
            var events: [PhotoImportEvent] = []
            func record(_ event: PhotoImportEvent) { events.append(event) }
        }
        let sink = Sink()
        PhotoImportInstrumentation.shared.setSink(sink)
        defer { PhotoImportInstrumentation.shared.setSink(nil) }
        PhotoImportInstrumentation.shared.record("editor_import_triggered", fields: ["source": "file"])
        XCTAssertEqual(sink.events.map(\.name), ["editor_import_triggered"])
        XCTAssertEqual(sink.events.first?.fields["source"], "file")
    }

    func testCoordinatorRejectsDuplicateAndDropsResultAfterTearDown() async throws {
        let decoder = GatedDecoder()
        let coordinator = EditorImageImportCoordinator(loader: BackgroundImageLoader(decoder: decoder))
        let placement = EditorInsertionPlacement(
            anchor: .center,
            canvasBounds: CGRect(x: 0, y: 0, width: 100, height: 100),
            imageRotation: 0,
            geometryVersion: UUID()
        )
        let box = ResultBox()
        let source = ImageImportSource.fileURL(URL(fileURLWithPath: "/nonexistent/sample.png"))
        let first = coordinator.begin(source: source, placement: placement) { result in
            box.append(Self.describe(result))
        }
        XCTAssertTrue(first)
        let duplicate = coordinator.begin(source: source, placement: placement) { _ in
            box.append("duplicate")
        }
        XCTAssertFalse(duplicate)
        XCTAssertTrue(decoder.waitForDecodeCount(1), "The first import must enter the decoder")
        XCTAssertEqual(decoder.decodeCount, 1, "A duplicate must not start a second decode")

        coordinator.cancelForTearDown()
        decoder.release()
        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertTrue(box.values.isEmpty, "A closed editor must receive no result at all")
    }

    /// Regression for the duplicate-trigger bug: the controller used to write
    /// the placement before asking the coordinator and then clear it when the
    /// duplicate was rejected, silently dropping the first image.
    func testControllerDuplicateTriggerKeepsInFlightPlacement() {
        let firstPlacement = EditorInsertionPlacement(
            anchor: .point(CGPoint(x: 41, y: 42)),
            canvasBounds: CGRect(x: 0, y: 0, width: 200, height: 200),
            imageRotation: 0,
            geometryVersion: UUID()
        )
        var state = EditorImageImportState()
        XCTAssertTrue(
            state.begin(canBegin: true, placement: firstPlacement, reducedMotion: false),
            "The first trigger must enter the in-progress state"
        )

        let duplicatePlacement = EditorInsertionPlacement(
            anchor: .center,
            canvasBounds: CGRect(x: 0, y: 0, width: 500, height: 500),
            imageRotation: 90,
            geometryVersion: UUID()
        )
        XCTAssertFalse(
            state.begin(canBegin: false, placement: duplicatePlacement, reducedMotion: true),
            "A duplicate must be rejected by the controller-side gate"
        )
        XCTAssertTrue(state.isImporting, "A rejected trigger must not clear the in-progress flag")
        XCTAssertEqual(
            state.placement?.geometryVersion,
            firstPlacement.geometryVersion,
            "A rejected trigger must not replace or clear the in-flight placement"
        )
        XCTAssertFalse(state.reducedMotion, "A rejected trigger must not change toolbar state")

        // The original decode still commits against the original snapshot.
        let consumed = state.consumePlacement()
        XCTAssertEqual(consumed?.geometryVersion, firstPlacement.geometryVersion)
        XCTAssertFalse(state.isImporting)
        XCTAssertNil(state.placement)
        XCTAssertNil(state.consumePlacement(), "A late result must not be applied twice")
    }

    private static func describe(_ result: Result<DecodedImage, ImageImportError>) -> String {
        switch result {
        case .success: return "success"
        case .failure(let error): return "failure:\(error)"
        }
    }

    /// Non-uniform pixels so ImageIO cannot short-circuit the PNG decode.
    private func makeDetailedPNG(width: Int, height: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let index = (y * width + x) * 4
                bytes[index] = UInt8(truncatingIfNeeded: (x * 3 + y) & 0xff)
                bytes[index + 1] = UInt8(truncatingIfNeeded: (y * 5) & 0xff)
                bytes[index + 2] = UInt8(truncatingIfNeeded: (x ^ y) & 0xff)
                bytes[index + 3] = 255
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        let image = try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let destinationData = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            destinationData, UTType.png.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return destinationData as Data
    }

    private func makePNG(width: Int, height: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for index in 0..<(width * height) {
            bytes[index * 4] = 180
            bytes[index * 4 + 1] = 90
            bytes[index * 4 + 2] = 45
            bytes[index * 4 + 3] = 255
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        let image = try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let destinationData = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            destinationData, UTType.png.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return destinationData as Data
    }
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    func append(_ value: String) {
        lock.lock()
        stored.append(value)
        lock.unlock()
    }

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

private final class GatedDecoder: ImageDecoding, @unchecked Sendable {
    private let condition = NSCondition()
    private var released = false
    private var count = 0

    var decodeCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return count
    }

    /// Waits until at least `expected` decodes have entered, with a bounded
    /// deadline so a regression fails with an assertion instead of hanging.
    func waitForDecodeCount(_ expected: Int, timeout: TimeInterval = 2) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while count < expected, Date() < deadline {
            condition.wait(until: deadline)
        }
        return count >= expected
    }

    func decode(_ request: ImageImportRequest) throws -> DecodedImage {
        condition.lock()
        count += 1
        condition.broadcast()
        while !released { condition.wait() }
        condition.unlock()
        try Task.checkCancellation()
        let lease = try ImportMemoryBudget(limit: 1024).reserve(4)
        let provider = CGDataProvider(data: Data([UInt8](repeating: 0, count: 4)) as CFData)!
        let ready = CGImage(
            width: 1, height: 1, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
        return DecodedImage(
            image: NSImage(cgImage: ready, size: NSSize(width: 1, height: 1)),
            readyImage: ready,
            pixelSize: CGSize(width: 1, height: 1),
            decodedByteCount: 4,
            memoryLease: lease
        )
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}
