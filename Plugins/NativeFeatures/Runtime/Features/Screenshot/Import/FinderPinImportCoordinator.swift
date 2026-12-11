#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
import AppKit
import Foundation

/// Queries Finder's selection off the main thread. The synchronous AppleScript
/// runs on a dedicated serial actor, so a slow Automation prompt cannot delay
/// the first visible toast (PASI-157 v2 §9.1).
protocol FinderSelectionReading: Sendable {
    func currentImageFileURLs() async throws -> [URL]
}

actor SystemFinderSelectionReader: FinderSelectionReading {
    func currentImageFileURLs() async throws -> [URL] {
        try FinderSelection.currentImageFileURLs()
    }

    func currentFileURLs() throws -> [URL] {
        try FinderSelection.currentFileURLs()
    }
}

/// The async face of the shared P0 decoder. Finder consumes the contract fixed
/// by PASI-158; it does not build a second read/decode pipeline.
protocol FinderImageLoading: Sendable {
    func decode(_ request: ImageImportRequest) async throws -> DecodedImage
}

extension BackgroundImageLoader: FinderImageLoading {}

/// Geometry captured on the main actor when the hotkey fires. Pin placement is
/// computed from this snapshot instead of the live cursor/screen, so moving the
/// mouse during a long batch cannot shift the whole stack.
struct PinLayoutContext: Sendable {
    let visibleFrame: CGRect
    let backingScaleFactor: CGFloat

    static func capture() -> PinLayoutContext {
        let cursor = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        return PinLayoutContext(
            visibleFrame: screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900),
            backingScaleFactor: screen?.backingScaleFactor ?? 2
        )
    }

    func fittedSize(for size: NSSize) -> NSSize {
        guard size.width > 0, size.height > 0 else { return size }
        let maxWidth = max(200, visibleFrame.width - 80)
        let maxHeight = max(200, visibleFrame.height - 80)
        let ratio = min(1.0, min(maxWidth / size.width, maxHeight / size.height))
        guard ratio < 1.0 else { return size }
        return NSSize(width: floor(size.width * ratio), height: floor(size.height * ratio))
    }

    func centeredOrigin(for size: NSSize) -> NSPoint {
        NSPoint(
            x: visibleFrame.midX - size.width / 2,
            y: visibleFrame.midY - size.height / 2
        )
    }

    /// Mirrors `PinLauncher.stackedOrigin` (28/-28, 8 distinct offsets, then a
    /// 10pt wrap) with the screen frame fixed at trigger time.
    func stackedOrigin(baseOrigin: NSPoint, index: Int, size: NSSize) -> NSPoint {
        let distinctIndex = index % 8
        let wrapIndex = index / 8
        let proposed = NSPoint(
            x: baseOrigin.x + CGFloat(distinctIndex) * 28 + CGFloat(wrapIndex) * 10,
            y: baseOrigin.y - CGFloat(distinctIndex) * 28 - CGFloat(wrapIndex) * 10
        )
        let maxX = max(visibleFrame.minX, visibleFrame.maxX - size.width)
        let maxY = max(visibleFrame.minY, visibleFrame.maxY - size.height)
        return NSPoint(
            x: min(max(proposed.x, visibleFrame.minX), maxX),
            y: min(max(proposed.y, visibleFrame.minY), maxY)
        )
    }
}

/// Presents one decoded image as a pin. Kept as a protocol so tests can assert
/// per-image presentation order without creating real windows.
@MainActor
protocol FinderPinPresenting {
    func present(_ decoded: DecodedImage, stackIndex: Int, baseOrigin: NSPoint, layout: PinLayoutContext)
}

struct SystemFinderPinPresenter: FinderPinPresenting {
    func present(_ decoded: DecodedImage, stackIndex: Int, baseOrigin: NSPoint, layout: PinLayoutContext) {
        PinLauncher.presentDecodedImage(
            decoded,
            stackIndex: stackIndex,
            baseOrigin: baseOrigin,
            layout: layout
        )
    }
}

/// Toast boundary. Tests record messages and durations instead of showing UI.
@MainActor
protocol FinderPinToastPresenting {
    func show(message: String, duration: TimeInterval)
}

struct SystemFinderPinToastPresenter: FinderPinToastPresenting {
    func show(message: String, duration: TimeInterval) {
        ScreenshotToast.show(message: message, duration: duration)
    }
}

struct FinderImportFailure {
    let index: Int
    let name: String
}

/// Process-wide single-batch coordinator for Finder pinning. The hotkey path
/// returns immediately; selection, decoding and presentation happen in a
/// structured task with the shared serial decoder (concurrency = 1).
@MainActor
final class FinderPinImportCoordinator {
    static let shared = FinderPinImportCoordinator()

    private var activeBatchID: UUID?
    private var batchTask: Task<Void, Never>?
    private var completedCount = 0
    private let progress: FinderImportProgressPresenting
    private let selectionReader: FinderSelectionReading
    private let imageLoader: FinderImageLoading
    private let presenter: FinderPinPresenting
    private let toastPresenter: FinderPinToastPresenting
    private let instrumentation: PhotoImportInstrumentation

    init(
        selectionReader: FinderSelectionReading = SystemFinderSelectionReader(),
        imageLoader: FinderImageLoading = BackgroundImageLoader.shared,
        presenter: FinderPinPresenting? = nil,
        toastPresenter: FinderPinToastPresenting? = nil,
        instrumentation: PhotoImportInstrumentation = .shared,
        progress: FinderImportProgressPresenting? = nil
    ) {
        self.selectionReader = selectionReader
        self.imageLoader = imageLoader
        self.presenter = presenter ?? SystemFinderPinPresenter()
        self.toastPresenter = toastPresenter ?? SystemFinderPinToastPresenter()
        self.instrumentation = instrumentation
        self.progress = progress ?? FinderImportProgressPanel()
    }

    var isBatchActive: Bool { activeBatchID != nil }

    /// Must only do gate/layout/first-toast/task creation on the main thread.
    /// Nothing here reads Finder or decodes an image.
    @discardableResult
    func start() -> Bool {
        guard activeBatchID == nil else {
            toastPresenter.show(message: L10n.imageImportInProgressWait, duration: 0.9)
            return false
        }

        let id = UUID()
        activeBatchID = id
        completedCount = 0
        updateProgress(total: nil)
        let layout = PinLayoutContext.capture()
        instrumentation.record("finder_triggered", fields: ["id": id.uuidString])
        toastPresenter.show(message: L10n.imageImportInProgressShort, duration: 1.5)
        instrumentation.record("finder_toast_requested", fields: ["count": "unknown"])

        // Task inherits MainActor isolation; the first await below yields the
        // run loop so the toast can actually fade in before Finder is queried.
        batchTask = Task(priority: .userInitiated) { [weak self] in
            await self?.beginBatch(id: id, layout: layout)
        }
        return true
    }

    func cancel(showSummary: Bool = true) {
        guard activeBatchID != nil else { return }
        activeBatchID = nil
        batchTask?.cancel()
        batchTask = nil
        progress.dismiss()
        if showSummary {
            toastPresenter.show(message: String(format: L10n.pinBatchCancelled, completedCount), duration: 2)
        }
        instrumentation.record("finder_cancelled", fields: ["completed": "\(completedCount)"])
    }

    private func updateProgress(total: Int?) {
        progress.update(completed: completedCount, total: total) { [weak self] in self?.cancel() }
    }

    private func beginBatch(id: UUID, layout: PinLayoutContext) async {
        let urls: [URL]
        do {
            urls = try await selectionReader.currentImageFileURLs()
        } catch {
            guard activeBatchID == id else { return }
            toastPresenter.show(message: error.localizedDescription, duration: 4)
            finish(id)
            return
        }
        guard activeBatchID == id else { return }

        instrumentation.record("finder_selection_resolved", fields: ["count": "\(urls.count)"])
        guard !urls.isEmpty else {
            toastPresenter.show(message: L10n.selectedImagePinNoImage, duration: 1.5)
            finish(id)
            return
        }

        toastPresenter.show(
            message: String(format: L10n.pinBatchImporting, urls.count),
            duration: 1.5
        )
        instrumentation.record("finder_toast_requested", fields: ["count": "\(urls.count)"])
        updateProgress(total: urls.count)
        await runBatch(urls, layout: layout, id: id)
    }

    private func runBatch(_ urls: [URL], layout: PinLayoutContext, id: UUID) async {
        var failures: [FinderImportFailure] = []
        var successOrdinal = 0
        var baseOrigin: NSPoint?

        for (index, url) in urls.enumerated() {
            guard activeBatchID == id else { return }
            let request = ImageImportRequest(
                id: UUID(),
                source: .fileURL(url),
                displayName: url.lastPathComponent,
                backingScaleFactor: layout.backingScaleFactor,
                displayPixelLimit: 2048
            )
            instrumentation.record("image_decode_began", fields: ["index": "\(index)"])
            do {
                let decoded = try await imageLoader.decode(request)
                instrumentation.record("image_decode_ended", fields: ["index": "\(index)"])
                guard activeBatchID == id else { return }
                if baseOrigin == nil {
                    baseOrigin = layout.centeredOrigin(for: layout.fittedSize(for: decoded.image.size))
                }
                presenter.present(
                    decoded,
                    stackIndex: successOrdinal,
                    baseOrigin: baseOrigin ?? layout.visibleFrame.origin,
                    layout: layout
                )
                successOrdinal += 1
                instrumentation.record(
                    "finder_image_presented",
                    fields: ["index": "\(index)", "stack": "\(successOrdinal - 1)"]
                )
            } catch is CancellationError {
                finish(id)
                return
            } catch {
                instrumentation.record("image_import_failed", fields: ["index": "\(index)"])
                guard activeBatchID == id else { return }
                failures.append(FinderImportFailure(index: index, name: url.lastPathComponent))
            }
            guard activeBatchID == id else { return }
            completedCount = index + 1
            updateProgress(total: urls.count)
        }

        guard activeBatchID == id else { return }
        showSummary(total: urls.count, successCount: successOrdinal, failures: failures)
        finish(id)
    }

    private func showSummary(total: Int, successCount: Int, failures: [FinderImportFailure]) {
        if successCount == total {
            let message = total == 1
                ? L10n.pinFromFinderHint
                : String(format: L10n.pinBatchImportedAll, total)
            toastPresenter.show(message: message, duration: 1.5)
        } else if successCount == 0 {
            toastPresenter.show(
                message: String(format: L10n.pinBatchAllFailed, total),
                duration: 3.0
            )
        } else {
            let names = failures.map { ImageImportDisplayName.truncated($0.name) }
            let message = names.count <= 2
                ? String(format: L10n.pinBatchPartialFailureWithNames, successCount, names.count, names.joined(separator: "、"))
                : String(format: L10n.pinBatchPartialFailure, successCount, names.count)
            toastPresenter.show(message: message, duration: 3.0)
        }
        instrumentation.record(
            "finder_summary",
            fields: ["success": "\(successCount)", "failed": "\(failures.count)"]
        )
    }

    private func finish(_ id: UUID) {
        guard activeBatchID == id else { return }
        activeBatchID = nil
        batchTask = nil
        progress.dismiss()
    }
}

#endif
