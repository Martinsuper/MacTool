import AppKit
@testable import NativeFeatureRuntime
import XCTest

@MainActor
final class FinderImportCancellationTests: XCTestCase {
    func testCancelWhileReadingFinderDiscardsLateSelectionAndAllowsRestart() async throws {
        let started = expectation(description: "selection suspended")
        let reader = DelayedSelectionReader(started: started)
        let progress = ProgressRecorder()
        let presenter = PinRecorder()
        let loader = HeldFinderLoader(started: nil)
        let coordinator = FinderPinImportCoordinator(
            selectionReader: reader, imageLoader: loader, presenter: presenter,
            toastPresenter: SilentToast(), progress: progress
        )
        XCTAssertTrue(coordinator.start())
        await fulfillment(of: [started], timeout: 3)
        progress.cancel?()
        XCTAssertFalse(coordinator.isBatchActive)
        XCTAssertEqual(progress.dismissCount, 1)
        XCTAssertTrue(coordinator.start())
        await reader.release()
        for _ in 0..<100 where coordinator.isBatchActive { await Task.yield() }
        XCTAssertFalse(coordinator.isBatchActive)
        let count = await loader.decodeCount
        XCTAssertEqual(count, 0, "Cancelled selection must never decode")
        XCTAssertTrue(presenter.images.isEmpty)
    }

    func testCancelAfterFirstPinKeepsItAndReleasesLateDecodeLease() async throws {
        let decoding = expectation(description: "second image decoding")
        let budget = ImportMemoryBudget(limit: 1_000_000)
        let loader = HeldFinderLoader(started: decoding, budget: budget)
        let presenter = PinRecorder()
        let progress = ProgressRecorder()
        let coordinator = FinderPinImportCoordinator(
            selectionReader: FixedSelectionReader(), imageLoader: loader, presenter: presenter,
            toastPresenter: SilentToast(), progress: progress
        )
        XCTAssertTrue(coordinator.start())
        await fulfillment(of: [decoding], timeout: 3)
        XCTAssertEqual(presenter.images.count, 1)
        XCTAssertEqual(progress.updates.last?.completed, 1)
        XCTAssertEqual(progress.updates.last?.total, 3)
        coordinator.cancel()
        XCTAssertFalse(coordinator.isBatchActive)
        await loader.release()
        // Await completion of the stale task's main-actor continuation.
        for _ in 0..<100 { await Task.yield() }
        XCTAssertEqual(presenter.images.count, 1)
        XCTAssertEqual(budget.currentReservedBytes, presenter.images.first?.memoryLease.bytes)
        presenter.images.removeAll()
        XCTAssertEqual(budget.currentReservedBytes, 0)
        let count = await loader.decodeCount
        XCTAssertEqual(count, 2, "Cancellation must not begin the third image")
        XCTAssertEqual(progress.dismissCount, 1)
    }

    func testProgressPanelCanBeDismissedAndReopened() {
        let panel = FinderImportProgressPanel()
        panel.update(completed: 0, total: nil, cancel: {})
        panel.update(completed: 1, total: 10, cancel: {})
        panel.dismiss()
        panel.update(completed: 0, total: 2, cancel: {})
        panel.dismiss()
    }
}

@MainActor
private final class ProgressRecorder: FinderImportProgressPresenting {
    var updates: [(completed: Int, total: Int?)] = []
    var dismissCount = 0
    var cancel: (() -> Void)?
    func update(completed: Int, total: Int?, cancel: @escaping () -> Void) {
        updates.append((completed, total))
        self.cancel = cancel
    }

    func dismiss() { dismissCount += 1; cancel = nil }
}

@MainActor
private final class PinRecorder: FinderPinPresenting {
    var images: [DecodedImage] = []
    func present(_ decoded: DecodedImage, stackIndex: Int, baseOrigin: NSPoint, layout: PinLayoutContext) {
        images.append(decoded)
    }
}

private struct SilentToast: FinderPinToastPresenting {
    func show(message: String, duration: TimeInterval) {}
}

private actor DelayedSelectionReader: FinderSelectionReading {
    let started: XCTestExpectation
    var continuation: CheckedContinuation<[URL], Never>?
    var calls = 0
    init(started: XCTestExpectation) { self.started = started }
    func currentImageFileURLs() async -> [URL] {
        calls += 1
        guard calls == 1 else { return [] }
        return await withCheckedContinuation {
            continuation = $0
            started.fulfill()
        }
    }

    func release() {
        continuation?.resume(returning: [URL(fileURLWithPath: "/tmp/late.png")])
        continuation = nil
    }
}

private struct FixedSelectionReader: FinderSelectionReading {
    func currentImageFileURLs() async -> [URL] {
        (1...3).map { URL(fileURLWithPath: "/tmp/\($0).png") }
    }
}

private actor HeldFinderLoader: FinderImageLoading {
    let started: XCTestExpectation?
    let budget: ImportMemoryBudget
    var decodeCount = 0
    var continuation: CheckedContinuation<Void, Never>?
    init(started: XCTestExpectation?, budget: ImportMemoryBudget = ImportMemoryBudget()) {
        self.started = started
        self.budget = budget
    }

    func decode(_ request: ImageImportRequest) async throws -> DecodedImage {
        decodeCount += 1
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try XCTUnwrap(context.makeImage())
        let decoded = DecodedImage(
            image: NSImage(cgImage: image, size: NSSize(width: 8, height: 8)), readyImage: image,
            pixelSize: CGSize(width: 8, height: 8), decodedByteCount: 256, memoryLease: try budget.reserve(256)
        )
        if decodeCount == 2 {
            await withCheckedContinuation {
                continuation = $0
                started?.fulfill()
            }
        }
        return decoded // Deliberately ignores cancellation, exercising the generation gate.
    }

    func release() { continuation?.resume(); continuation = nil }
}
