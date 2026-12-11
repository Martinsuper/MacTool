import AppKit
import Foundation
@testable import NativeFeatureRuntime
import XCTest

/// PASI-156 / AC2–AC3 coverage for the Finder batch coordinator. All imports
/// are injected, so these tests never need Finder Automation permission or a
/// live screenshot session.
@MainActor
final class FinderPinImportTests: XCTestCase {
    func testBatchReturnsImmediatelyAndPresentsInSelectionOrder() async throws {
        let recorder = BatchRecorder()
        let expectedPresents = 3
        recorder.presentationExpectation = expectation(description: "three pins presented")
        recorder.presentationExpectation?.expectedFulfillmentCount = expectedPresents

        let images = try [40, 30, 20].map { try makeDecoded(width: $0) }
        let coordinator = makeCoordinator(
            urls: makeURLs(["first.png", "second.png", "third.png"]),
            outcomes: images,
            recorder: recorder
        )
        let sink = RecordingSink()
        PhotoImportInstrumentation.shared.setSink(sink)
        defer { PhotoImportInstrumentation.shared.setSink(nil) }

        XCTAssertTrue(coordinator.start())
        // The hotkey handler is done before the query starts: no decode, one
        // generic in-progress toast requested on the calling thread.
        XCTAssertEqual(recorder.toasts.count, 1)
        XCTAssertEqual(recorder.toasts[0].message, L10n.imageImportInProgressShort)
        XCTAssertEqual(recorder.toasts[0].duration, 1.5)
        XCTAssertTrue(recorder.decodeNames.isEmpty)
        XCTAssertTrue(coordinator.isBatchActive)

        await fulfillment(of: [try XCTUnwrap(recorder.presentationExpectation)], timeout: 5)

        XCTAssertFalse(coordinator.isBatchActive)
        XCTAssertEqual(recorder.decodeNames, ["first.png", "second.png", "third.png"])
        XCTAssertEqual(recorder.presented.map(\.width), [40, 30, 20])
        XCTAssertEqual(recorder.presented.map(\.stackIndex), [0, 1, 2])
        XCTAssertEqual(recorder.toasts.last?.message, String(format: L10n.pinBatchImportedAll, 3))
        XCTAssertEqual(recorder.toasts.last?.duration, 1.5)

        let names = sink.events.map(\.name)
        let selection = try XCTUnwrap(names.firstIndex(of: "finder_selection_resolved"))
        let countToast = names.lastIndex(of: "finder_toast_requested")
        let firstDecode = try XCTUnwrap(names.firstIndex(of: "image_decode_began"))
        let firstPresent = try XCTUnwrap(names.firstIndex(of: "finder_image_presented"))
        XCTAssertLessThan(selection, try XCTUnwrap(countToast))
        XCTAssertLessThan(try XCTUnwrap(countToast), firstDecode)
        XCTAssertLessThan(firstDecode, firstPresent)
        XCTAssertEqual(sink.events.filter { $0.name == "finder_image_presented" }.count, 3)
    }

    func testSlowFinderQueryNeverBlocksTheTrigger() async throws {
        let recorder = BatchRecorder()
        recorder.presentationExpectation = expectation(description: "pin presented")
        let decoded = try makeDecoded(width: 24)
        let coordinator = makeCoordinator(
            urls: makeURLs(["slow.png"]),
            outcomes: [decoded],
            recorder: recorder,
            queryDelayNanoseconds: 400_000_000
        )

        XCTAssertTrue(coordinator.start())
        XCTAssertEqual(recorder.toasts.map(\.message), [L10n.imageImportInProgressShort])
        XCTAssertTrue(recorder.decodeNames.isEmpty)

        // The reader is still suspended; the generic first frame is the only
        // feedback and no image has started decoding yet.
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(recorder.decodeNames.isEmpty)
        XCTAssertEqual(recorder.toasts.count, 1)

        await fulfillment(of: [try XCTUnwrap(recorder.presentationExpectation)], timeout: 5)
        XCTAssertEqual(recorder.toasts[1].message, String(format: L10n.pinBatchImporting, 1))
        XCTAssertEqual(recorder.presented.count, 1)
    }

    func testPartialFailureKeepsSuccessesAndListsUpToTwoNames() async throws {
        let recorder = BatchRecorder()
        recorder.presentationExpectation = expectation(description: "two pins presented")
        recorder.presentationExpectation?.expectedFulfillmentCount = 2
        let first = try makeDecoded(width: 18)
        let third = try makeDecoded(width: 12)
        let coordinator = makeCoordinator(
            urls: makeURLs(["ok-a.png", "broken-b.png", "ok-c.png", "broken-d.png"]),
            outcomes: [first, nil, third, nil],
            recorder: recorder
        )
        let sink = RecordingSink()
        PhotoImportInstrumentation.shared.setSink(sink)
        defer { PhotoImportInstrumentation.shared.setSink(nil) }

        XCTAssertTrue(coordinator.start())
        await fulfillment(of: [try XCTUnwrap(recorder.presentationExpectation)], timeout: 5)
        // Give the batch its final summary after the last failure.
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(recorder.presented.map(\.width), [18, 12])
        XCTAssertEqual(recorder.presented.map(\.stackIndex), [0, 1])
        XCTAssertEqual(
            recorder.toasts.last?.message,
            String(format: L10n.pinBatchPartialFailureWithNames, 2, 2, "broken-b.png、broken-d.png")
        )
        XCTAssertEqual(recorder.toasts.last?.duration, 3.0)
        XCTAssertEqual(sink.events.filter { $0.name == "image_import_failed" }.count, 2)
        XCTAssertFalse(coordinator.isBatchActive)
    }

    func testMoreThanTwoFailuresReportCountOnly() async throws {
        let recorder = BatchRecorder()
        recorder.presentationExpectation = expectation(description: "two pins presented")
        recorder.presentationExpectation?.expectedFulfillmentCount = 2
        let first = try makeDecoded(width: 30)
        let second = try makeDecoded(width: 20)
        let coordinator = makeCoordinator(
            urls: makeURLs(["a.png", "b.png", "c.png", "d.png", "e.png", "f.png"]),
            outcomes: [first, nil, second, nil, nil, nil],
            recorder: recorder
        )

        XCTAssertTrue(coordinator.start())
        await fulfillment(of: [try XCTUnwrap(recorder.presentationExpectation)], timeout: 5)
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(recorder.presented.count, 2)
        XCTAssertEqual(
            recorder.toasts.last?.message,
            String(format: L10n.pinBatchPartialFailure, 2, 4)
        )
        XCTAssertEqual(recorder.toasts.last?.duration, 3.0)
    }

    func testAllFailuresShowNoWindowsAndOneSummary() async throws {
        let recorder = BatchRecorder()
        recorder.toastExpectation = expectation(description: "summary toast shown")
        recorder.toastExpectation?.expectedFulfillmentCount = 3
        let coordinator = makeCoordinator(
            urls: makeURLs(["bad-one.png", "bad-two.png"]),
            outcomes: [nil, nil],
            recorder: recorder
        )

        XCTAssertTrue(coordinator.start())
        await fulfillment(of: [try XCTUnwrap(recorder.toastExpectation)], timeout: 5)

        XCTAssertTrue(recorder.presented.isEmpty)
        XCTAssertEqual(
            recorder.toasts.last?.message,
            String(format: L10n.pinBatchAllFailed, 2)
        )
        XCTAssertEqual(recorder.toasts.last?.duration, 3.0)
        XCTAssertFalse(coordinator.isBatchActive)
    }

    func testDuplicateTriggerIsRejectedWithoutSecondBatch() async throws {
        let recorder = BatchRecorder()
        recorder.presentationExpectation = expectation(description: "pin presented")
        let decoded = try makeDecoded(width: 16)
        let coordinator = makeCoordinator(
            urls: makeURLs(["once.png"]),
            outcomes: [decoded],
            recorder: recorder,
            queryDelayNanoseconds: 200_000_000
        )

        XCTAssertTrue(coordinator.start())
        XCTAssertFalse(coordinator.start())
        XCTAssertEqual(recorder.toasts.last?.message, L10n.imageImportInProgressWait)
        XCTAssertEqual(recorder.toasts.last?.duration, 0.9)

        await fulfillment(of: [try XCTUnwrap(recorder.presentationExpectation)], timeout: 5)
        XCTAssertEqual(recorder.decodeNames.count, 1)
        XCTAssertEqual(recorder.presented.count, 1)
        XCTAssertFalse(coordinator.isBatchActive)
    }

    func testPinWindowDismissReleasesTheMemoryLease() throws {
        let budget = ImportMemoryBudget(limit: 10_000_000)
        let window = PinWindow(
            contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        do {
            let lease = try budget.reserve(1_000)
            window.memoryLease = lease
            XCTAssertEqual(budget.currentReservedBytes, 1_000)
        }

        window.dismiss()

        XCTAssertNil(window.memoryLease)
        XCTAssertEqual(budget.currentReservedBytes, 0)
    }

    #if DEBUG
    func testDebugVisibilityProbeReportsAnActuallyVisibleToast() async throws {
        ScreenshotToast.show(message: "PASI-156 probe", duration: 5)
        defer { ScreenshotToast.dismiss() }

        let exp = expectation(description: "toast becomes visible")
        var observedNumber = 0
        let poller = PollBox()
        let deadline = Date().addingTimeInterval(2)
        poller.block = {
            if let state = ScreenshotToast.debugCurrentVisibility(),
               state.isVisible, state.alphaValue > 0 {
                observedNumber = state.windowNumber
                exp.fulfill()
            } else if Date() < deadline {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    poller.block?()
                }
            } else {
                exp.fulfill()
            }
        }
        DispatchQueue.main.async { poller.block?() }
        await fulfillment(of: [exp], timeout: 3)

        XCTAssertGreaterThan(observedNumber, 0)
    }
    #endif

    func testPermissionDeniedFinishesBatchWithoutEmptySelectionMessage() async {
        let recorder = BatchRecorder()
        recorder.toastExpectation = expectation(description: "selection error reported")
        recorder.toastExpectation?.expectedFulfillmentCount = 2
        let coordinator = FinderPinImportCoordinator(
            selectionReader: DeniedSelectionReader(),
            imageLoader: StubLoader(outcomes: [], recorder: recorder),
            presenter: StubPresenter(recorder: recorder),
            toastPresenter: StubToastPresenter(recorder: recorder),
            progress: StubProgressPresenter()
        )
        XCTAssertTrue(coordinator.start())
        await fulfillment(of: [recorder.toastExpectation!], timeout: 2)
        XCTAssertFalse(coordinator.isBatchActive)
        XCTAssertEqual(recorder.toasts.last?.message, FinderSelectionError.permissionDenied.localizedDescription)
        XCTAssertTrue(recorder.decodeNames.isEmpty)
    }

    // MARK: - Fixtures

    private func makeCoordinator(
        urls: [URL],
        outcomes: [DecodedImage?],
        recorder: BatchRecorder,
        queryDelayNanoseconds: UInt64 = 0
    ) -> FinderPinImportCoordinator {
        FinderPinImportCoordinator(
            selectionReader: StubReader(urls: urls, delayNanoseconds: queryDelayNanoseconds),
            imageLoader: StubLoader(outcomes: outcomes, recorder: recorder),
            presenter: StubPresenter(recorder: recorder),
            toastPresenter: StubToastPresenter(recorder: recorder),
            progress: StubProgressPresenter()
        )
    }

    private func makeURLs(_ names: [String]) -> [URL] {
        names.map { URL(fileURLWithPath: "/tmp/\($0)") }
    }

    private func makeDecoded(width: Int) throws -> DecodedImage {
        let data = try TestImage.png(width: width, height: max(1, width / 2))
        return try SystemImageDecoder().decode(
            ImageImportRequest(
                id: UUID(),
                source: .clipboardData(data, contentType: .png),
                displayName: "\(width).png",
                canvasColorSpace: CGColorSpaceCreateDeviceRGB(),
                canvasBounds: CGRect(x: 0, y: 0, width: 1200, height: 800),
                backingScaleFactor: 2
            )
        )
    }
}

private final class BatchRecorder: @unchecked Sendable {
    struct Presentation {
        let width: CGFloat
        let stackIndex: Int
        let origin: CGPoint
    }

    struct Toast {
        let message: String
        let duration: TimeInterval
    }

    var toasts: [Toast] = []
    var decodeNames: [String] = []
    var decodeCursor = 0
    var presented: [Presentation] = []
    var presentationExpectation: XCTestExpectation?
    var toastExpectation: XCTestExpectation?

    func recordPresentation(_ presentation: Presentation) {
        presented.append(presentation)
        presentationExpectation?.fulfill()
    }

    func recordToast(_ toast: Toast) {
        toasts.append(toast)
        toastExpectation?.fulfill()
    }
}

private struct StubReader: FinderSelectionReading {
    let urls: [URL]
    let delayNanoseconds: UInt64

    func currentImageFileURLs() async -> [URL] {
        if delayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: delayNanoseconds)
        }
        return urls
    }
}

private struct StubLoader: FinderImageLoading {
    let outcomes: [DecodedImage?]
    let recorder: BatchRecorder

    func decode(_ request: ImageImportRequest) async throws -> DecodedImage {
        recorder.decodeNames.append(request.displayName ?? "")
        let index = recorder.decodeCursor
        recorder.decodeCursor += 1
        guard index < outcomes.count, let image = outcomes[index] else {
            throw ImageImportError.unreadableSource
        }
        return image
    }
}

private struct StubPresenter: FinderPinPresenting {
    let recorder: BatchRecorder

    func present(_ decoded: DecodedImage, stackIndex: Int, baseOrigin: NSPoint, layout: PinLayoutContext) {
        recorder.recordPresentation(
            BatchRecorder.Presentation(
                width: decoded.pixelSize.width,
                stackIndex: stackIndex,
                origin: layout.stackedOrigin(baseOrigin: baseOrigin, index: stackIndex, size: decoded.image.size)
            )
        )
    }
}

private struct StubToastPresenter: FinderPinToastPresenting {
    let recorder: BatchRecorder

    func show(message: String, duration: TimeInterval) {
        recorder.recordToast(BatchRecorder.Toast(message: message, duration: duration))
    }
}

private final class RecordingSink: PhotoImportLogSink {
    var events: [PhotoImportEvent] = []

    func record(_ event: PhotoImportEvent) {
        events.append(event)
    }
}

private final class PollBox {
    var block: (() -> Void)?
}

private enum TestImage {
    enum Failure: Error { case unavailable }

    static func png(width: Int, height: Int) throws -> Data {
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw Failure.unavailable }
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { throw Failure.unavailable }
        let representation = NSBitmapImageRep(cgImage: image)
        guard let data = representation.representation(using: .png, properties: [:]) else {
            throw Failure.unavailable
        }
        return data
    }
}

@MainActor
private final class StubProgressPresenter: FinderImportProgressPresenting {
    func update(completed: Int, total: Int?, cancel: @escaping () -> Void) {}
    func dismiss() {}
}

private struct DeniedSelectionReader: FinderSelectionReading {
    func currentImageFileURLs() async throws -> [URL] {
        throw FinderSelectionError.permissionDenied
    }
}
