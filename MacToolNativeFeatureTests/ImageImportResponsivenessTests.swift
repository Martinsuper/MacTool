import AppKit
import ImageIO
@testable import NativeFeatureRuntime
import QuartzCore
import UniformTypeIdentifiers
import XCTest

/// Measures a user's import into an already visible editor. Raw continuous
/// samples also retain setup time, so a slow setup cannot silently disappear.
@MainActor
final class ImageImportResponsivenessTests: XCTestCase {
    func testTenVisibleLargeImageImports() throws {
        let fixture = try Self.makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        // The production editor lives in a borderless overlay panel, not a
        // titled window with lazily initialized AppKit titlebar controls.
        let window = NSPanel(
            contentRect: CGRect(x: 100, y: 100, width: 1000, height: 650),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        window.level = .floating
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.contentView = nil; window.orderOut(nil) }
        let budget = ImportMemoryBudget(limit: 384 * 1024 * 1024)
        let recorder = ImportRunloopRecorder()
        recorder.start()
        defer { recorder.stop() }
        var iterations: [[String: Any]] = []
        for iteration in 1...10 {
            let metrics = try autoreleasepool {
                try runImport(fixture, window: window, budget: budget, recorder: recorder, index: iteration)
            }
            iterations.append(metrics)
            XCTAssertEqual(budget.currentReservedBytes, 0, "Closing an editor releases both original and preview leases")
        }
        #if DEBUG
        let configuration = "Debug"
        let reportName = "image-import-responsiveness-debug.json"
        #else
        let configuration = "Release"
        let reportName = "image-import-responsiveness.json"
        #endif
        let report: [String: Any] = [
            "configuration": configuration,
            "measurement": "continuous 1ms main-queue timer, trigger through display submission; separate bitmap raster and actual-pixel UI checks",
            "fixture": "5000x5000 seeded RGBA PNG", "iterations": iterations, "samples": recorder.samples,
            "acceptanceApprovedOn": "2026-12-02", "coldStartThresholdMs": 500, "steadyStateThresholdMs": 16, "maxLifecycleIntervalMs": recorder.samples.map { $0["intervalMs"] ?? 0 }.max() ?? 0
        ]
        let output = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("DerivedData/acceptance")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent(reportName), options: .atomic)
        for row in iterations {
            // The acceptance budget is for optimized Release builds. Debug
            // still exercises the full pipeline and retains all raw timings.
            #if !DEBUG
            let limit: Double = (row["iteration"] as? Int) == 1 ? 500 : 16
            XCTAssertLessThan(try XCTUnwrap(row["maxImportIntervalMs"] as? Double), limit, "\(row)")
            XCTAssertLessThan(try XCTUnwrap(row["commitMs"] as? Double), 16)
            XCTAssertLessThan(try XCTUnwrap(row["rasterMs"] as? Double), limit)
            #endif
        }
    }

    private func runImport(
        _ fixture: URL, window: NSWindow, budget: ImportMemoryBudget,
        recorder: ImportRunloopRecorder, index: Int
    ) throws -> [String: Any] {
        let screen = try XCTUnwrap(NSScreen.main)
        let host = SelectionView(frame: CGRect(x: 0, y: 0, width: 1000, height: 650))
        let selection = CGRect(x: 100, y: 100, width: 800, height: 450)
        host.updateSelectionRect(selection)
        host.selectionLocked = true
        window.contentView = host
        let base = try XCTUnwrap(CGContext(
            data: nil, width: 800, height: 450, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        base.setFillColor(CGColor(red: 0.92, green: 0.94, blue: 0.97, alpha: 1))
        base.fill(CGRect(x: 0, y: 0, width: 800, height: 450))
        // Use the actual editor controller, selection host and toolbars. A
        // bare synthetic canvas does not represent the already-open editor.
        let editor = EditWindowController(
            captureRect: selection, screen: screen, selectionRect: selection,
            selectionViewRect: selection, hostSelectionView: host,
            overrideBaseImage: NSImage(cgImage: try XCTUnwrap(base.makeImage()), size: selection.size),
            onComplete: { _ in }
        )
        editor.show()
        let canvas = try XCTUnwrap(findCanvas(in: host))
        defer { editor.tearDown(); window.makeFirstResponder(nil); window.contentView = nil }
        window.displayIfNeeded()
        CATransaction.flush()
        // The user chooses a file after the editor is visible. Let the timer
        // deliver pending setup samples BEFORE the trigger; do not reset it.
        pumpRunloop(for: 0.05)
        let coordinator = EditorImageImportCoordinator(
            loader: BackgroundImageLoader(decoder: SystemImageDecoder(budget: budget))
        )
        let placement = canvas.captureInsertionPlacement()
        let trigger = CACurrentMediaTime()
        var result: Result<DecodedImage, ImageImportError>?
        XCTAssertTrue(coordinator.begin(source: .fileURL(fixture), placement: placement) { result = $0 })
        let triggerReturn = CACurrentMediaTime()
        canvas.activeTool = .line
        canvas.activeTool = .rectangle
        canvas.activeTool = .none
        let deadline = Date().addingTimeInterval(30)
        while result == nil, Date() < deadline { pumpRunloop(for: 0.002) }
        let decoded = try XCTUnwrap(result).get()
        let callback = CACurrentMediaTime()
        let commitStart = CACurrentMediaTime()
        XCTAssertTrue(canvas.insertDecodedImage(decoded, using: placement))
        let commitMs = (CACurrentMediaTime() - commitStart) * 1000
        let screenStart = CACurrentMediaTime()
        canvas.displayIfNeeded()
        CATransaction.flush()
        let screenMs = (CACurrentMediaTime() - screenStart) * 1000
        pumpRunloop(for: 0.005)
        let visible = CACurrentMediaTime()
        let intervals = recorder.samples.filter {
            let end = $0["time"] ?? 0
            let start = end - ($0["intervalMs"] ?? 0) / 1000
            return end > trigger && start < visible
        }.compactMap { $0["intervalMs"] }
        XCTAssertFalse(intervals.isEmpty)
        let rasterStart = CACurrentMediaTime()
        let bitmap = try XCTUnwrap(canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds))
        canvas.cacheDisplay(in: canvas.bounds, to: bitmap)
        let rasterMs = (CACurrentMediaTime() - rasterStart) * 1000
        XCTAssertTrue(canvas.undo())
        XCTAssertTrue(canvas.redo())
        return [
            "iteration": index, "trigger": trigger, "triggerReturn": triggerReturn,
            "callback": callback, "displaySubmitted": visible,
            "commitMs": commitMs, "rasterMs": rasterMs, "screenSubmissionMs": screenMs,
            "maxImportIntervalMs": intervals.max() ?? .infinity,
            "sampleCount": intervals.count, "originalBytes": decoded.memoryLease.bytes,
            "previewBytes": decoded.displayPreview?.memoryLease.bytes ?? 0
        ]
    }

    private func findCanvas(in view: NSView) -> EditCanvasView? {
        if let canvas = view as? EditCanvasView { return canvas }
        return view.subviews.lazy.compactMap { self.findCanvas(in: $0) }.first
    }

    private func pumpRunloop(for seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.current.run(mode: .default, before: deadline)
        }
    }

    nonisolated private static func makeFixture() throws -> URL {
        try autoreleasepool {
            let side = 5000
            var bytes = [UInt32](repeating: 0, count: side * side)
            var seed: UInt32 = 0x12345678
            for index in bytes.indices {
                seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5
                bytes[index] = seed | 0xff000000
            }
            let data = bytes.withUnsafeBytes { Data($0) }
            let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
            let image = try XCTUnwrap(CGImage(
                width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
            ))
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("mactool-acceptance-\(UUID().uuidString).png")
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            return url
        }
    }
}

@MainActor
private final class ImportRunloopRecorder {
    var samples: [[String: Double]] = []
    private var timer: DispatchSourceTimer?
    private var lastTick = CACurrentMediaTime()
    func start() {
        lastTick = CACurrentMediaTime()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(1), leeway: .microseconds(100))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = CACurrentMediaTime()
                self.samples.append(["time": now, "intervalMs": (now - self.lastTick) * 1000])
                self.lastTick = now
            }
        }
        self.timer = timer
        timer.resume()
    }

    func stop() { timer?.cancel(); timer = nil }
}
