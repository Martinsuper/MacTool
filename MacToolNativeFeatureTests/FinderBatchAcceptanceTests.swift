import AppKit
@testable import NativeFeatureRuntime
import QuartzCore
import XCTest

/// Uses real files, the production decoder, progress panel, toast and pin
/// presenter. Only Finder's selection lookup is injected, so no Automation
/// permission or changes to the user's Finder selection are required.
@MainActor
final class FinderBatchAcceptanceTests: XCTestCase {
    func testTenLargeFilesShowFeedbackAndOpenOnePinPerImage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mactool-batch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 5000, height: 5000, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 5000, height: 5000))
        let representation = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        let first = root.appendingPathComponent("00.png")
        try XCTUnwrap(representation.representation(using: .png, properties: [:])).write(to: first)
        var urls = [first]
        for index in 1..<10 {
            let url = root.appendingPathComponent(String(format: "%02d.png", index))
            try FileManager.default.linkItem(at: first, to: url)
            urls.append(url)
        }
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        let budget = ImportMemoryBudget()
        defer {
            for pin in NSApp.windows.compactMap({ $0 as? PinWindow }) where !existing.contains(ObjectIdentifier(pin)) {
                pin.dismiss()
            }
            ScreenshotToast.dismiss()
        }
        try autoreleasepool {
            let coordinator = FinderPinImportCoordinator(
                selectionReader: AcceptanceSelection(urls: urls),
                imageLoader: BackgroundImageLoader(decoder: SystemImageDecoder(budget: budget))
            )
            let start = CACurrentMediaTime()
            XCTAssertTrue(coordinator.start())
            XCTAssertLessThan(CACurrentMediaTime() - start, 1, "Initial feedback must not wait for decode")
            var visibleToast = false
            var toastDelay: Double?
            let deadline = Date().addingTimeInterval(30)
            while coordinator.isBatchActive, Date() < deadline {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.005))
                #if DEBUG
                if !visibleToast, let toast = ScreenshotToast.debugCurrentVisibility(), toast.isVisible, toast.alphaValue > 0 {
                    visibleToast = true
                    toastDelay = CACurrentMediaTime() - start
                }
                #endif
            }
            XCTAssertFalse(coordinator.isBatchActive)
            #if DEBUG
            XCTAssertTrue(visibleToast)
            XCTAssertLessThan(try XCTUnwrap(toastDelay), 1)
            #endif
            let pins = NSApp.windows.compactMap { $0 as? PinWindow }.filter { !existing.contains(ObjectIdentifier($0)) }
            XCTAssertEqual(pins.count, 10)
            XCTAssertTrue(pins.allSatisfy(\.isVisible))
            XCTAssertTrue(pins.allSatisfy { ($0.contentView as? PinContentView)?.image?.size.width == 5000 })
            XCTAssertGreaterThan(budget.currentReservedBytes, 1_000_000_000)
            for pin in pins { pin.dismiss() }
        }
        XCTAssertEqual(budget.currentReservedBytes, 0)
    }
}

private struct AcceptanceSelection: FinderSelectionReading {
    let urls: [URL]
    func currentImageFileURLs() async -> [URL] { urls }
}
