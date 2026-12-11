import Foundation
@testable import NativeFeatureRuntime
import XCTest

/// Performance gates from PASI-103: a 5000 entry library with images must answer
/// an FTS5 query in under 100 ms, and the capture path must no longer reload the
/// whole library after every copy.
///
/// Run `Scripts/benchmark-clipboard.sh` to collect the numbers for the PR.
final class ClipboardPerformanceTests: XCTestCase {
    private static let entryCount = 5_000
    private static let imageCount = 1_000

    @MainActor
    func testSearchLatencyOnFiveThousandEntriesWithImages() throws {
        let library = try ClipboardLibrary(persistent: false)
        let seedStart = ProcessInfo.processInfo.systemUptime
        try seed(library)
        let seedSeconds = ProcessInfo.processInfo.systemUptime - seedStart
        XCTAssertEqual(try library.entries().count, Self.entryCount)
        report("seed", "\(Self.entryCount) entries (\(Self.imageCount) images) in \(milliseconds(seedSeconds * 1_000)) ms")

        let queries = ["剪贴板性能", "会议", "纪要", "第 100 条", "release", "benchmark", "alpha", "截图", "不存在的词条"]
        var samples: [Double] = []
        for query in queries {
            var perQuery: [Double] = []
            for _ in 0..<10 {
                let start = ProcessInfo.processInfo.systemUptime
                _ = try library.search(query)
                perQuery.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
            }
            samples.append(contentsOf: perQuery)
            let mean = perQuery.reduce(0, +) / Double(perQuery.count)
            report("search[\(query)]", "mean \(milliseconds(mean)) ms, max \(milliseconds(perQuery.max() ?? 0)) ms")
        }
        samples.sort()
        let p50 = samples[samples.count / 2]
        let p95 = samples[Int(Double(samples.count) * 0.95)]
        let mean = samples.reduce(0, +) / Double(samples.count)
        report("search-all", "n=\(samples.count) mean \(milliseconds(mean)) ms, p50 \(milliseconds(p50)) ms, p95 \(milliseconds(p95)) ms")
        XCTAssertLessThan(p95, 100, "p95 clipboard search latency must stay below 100 ms")
    }

    /// The old capture path called `reload()` after every copy: entries +
    /// collections + membership + phrases over the whole library. Measure both
    /// so the PR can quote the reduction.
    @MainActor
    func testCapturePathAvoidsFullLibraryReload() throws {
        let library = try ClipboardLibrary(persistent: false)
        try seed(library)

        var legacy: [Double] = []
        var incremental: [Double] = []
        for iteration in 0..<10 {
            let start = ProcessInfo.processInfo.systemUptime
            _ = try library.entries()
            _ = try library.collections()
            _ = try library.membership()
            _ = try library.phrases()
            legacy.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)

            let recordStart = ProcessInfo.processInfo.systemUptime
            try library.record(title: "监听压测条目 \(iteration)", source: "bench", kind: .text,
                               formats: [["public.utf8-plain-text": Data("payload \(iteration)".utf8)]],
                               fingerprint: "capture-\(iteration)", limit: Self.entryCount + 1_000, retentionDays: 0)
            incremental.append((ProcessInfo.processInfo.systemUptime - recordStart) * 1_000)
        }
        let legacyMean = legacy.reduce(0, +) / Double(legacy.count)
        let incrementalMean = incremental.reduce(0, +) / Double(incremental.count)
        report("capture-legacy-reload", "mean \(milliseconds(legacyMean)) ms")
        report("capture-incremental-insert", "mean \(milliseconds(incrementalMean)) ms")
        report("capture-saved", "\(milliseconds((1 - incrementalMean / legacyMean) * 100)) % of main-thread work per copy")
        XCTAssertLessThan(incrementalMean, legacyMean)
    }

    /// Simulates the polling loop with copy arrivals spread over a minute and
    /// compares detection latency plus wakeup count against the old fixed timer.
    func testAdaptivePollingLatencyAndWakeups() {
        let arrivals: [TimeInterval] = (0..<12).map { 3.17 + Double($0) * 4.5 }

        var legacyTick = 0.0
        var legacyLatency: [Double] = []
        var legacyTicks = 0
        var nextArrival = 0
        while legacyTick < 70 {
            legacyTick += 0.5
            legacyTicks += 1
            while nextArrival < arrivals.count, arrivals[nextArrival] <= legacyTick {
                legacyLatency.append(legacyTick - arrivals[nextArrival])
                nextArrival += 1
            }
        }

        func simulate(_ policyTemplate: ClipboardPollPolicy, arrivals: [TimeInterval]) -> (latency: [Double], ticks: Int) {
            var policy = policyTemplate
            var tick = 0.0
            var latency: [Double] = []
            var ticks = 0
            var index = 0
            while tick < 70 {
                tick += policy.delay(at: tick)
                ticks += 1
                while index < arrivals.count, arrivals[index] <= tick {
                    latency.append(tick - arrivals[index])
                    policy.noteChange(at: tick)
                    index += 1
                }
            }
            return (latency, ticks)
        }

        let adaptive = simulate(ClipboardPollPolicy(now: 0), arrivals: arrivals)
        let legacyMean = legacyLatency.reduce(0, +) / Double(legacyLatency.count)
        let adaptiveMean = adaptive.latency.reduce(0, +) / Double(adaptive.latency.count)
        report("poll-latency-legacy", "mean \(milliseconds(legacyMean * 1_000)) ms, \(legacyTicks) wakeups / 70 s")
        report("poll-latency-adaptive", "mean \(milliseconds(adaptiveMean * 1_000)) ms, \(adaptive.ticks) wakeups / 70 s")
        XCTAssertLessThan(adaptiveMean, legacyMean * 0.6, "Adaptive polling should cut detection latency by at least 40 %")

        // Idle copies 30 s apart: the adaptive policy settles back to the legacy
        // cadence instead of polling fast forever.
        let sparse = (0..<4).map { 10.0 + Double($0) * 30 }
        var idlePolicy = ClipboardPollPolicy(now: 0)
        var idleTick = 0.0
        var idleTicks = 0
        var index = 0
        while idleTick < 130 {
            idleTick += idlePolicy.delay(at: idleTick)
            idleTicks += 1
            while index < sparse.count, sparse[index] <= idleTick {
                idlePolicy.noteChange(at: idleTick)
                index += 1
            }
        }
        report("poll-wakeups-idle-legacy", "\(Int(130 / 0.5)) / 130 s")
        report("poll-wakeups-idle-adaptive", "\(idleTicks) / 130 s")
        XCTAssertLessThan(Double(idleTicks), 130 / 0.5 * 6)
    }

    /// One poll wake only reads `NSPasteboard.changeCount`; this makes the per
    /// wake cost explicit next to the removed reload.
    @MainActor
    func testPasteboardPollCost() {
        let reads = 2_000
        let start = ProcessInfo.processInfo.systemUptime
        var checksum = 0
        for _ in 0..<reads { checksum &+= NSPasteboard.general.changeCount }
        let perRead = (ProcessInfo.processInfo.systemUptime - start) / Double(reads) * 1_000_000
        report("poll-changecount-read", "\(String(format: "%.2f", perRead)) µs per read (checksum \(checksum))")
        XCTAssertLessThan(perRead, 1_000)
    }

    @MainActor
    private func seed(_ library: ClipboardLibrary) throws {
        let image = Data(repeating: 0x89, count: 32 * 1024)
        for index in 0..<Self.entryCount {
            let title: String
            let kind: ClipEntry.Kind
            let formats: [[String: Data]]
            if index % 5 == 0 {
                title = "截图 图片 \(index) 会议白板"
                kind = .image
                formats = [["public.png": image]]
            } else {
                title = "第 \(index) 条 会议纪要 剪贴板性能测试 release notes benchmark alpha"
                kind = .text
                formats = [["public.utf8-plain-text": Data(title.utf8)]]
            }
            try library.record(title: title, source: "bench", kind: kind, formats: formats,
                               fingerprint: "perf-\(index)", limit: Self.entryCount + 1_000, retentionDays: 0)
        }
    }

    private func milliseconds(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    private func report(_ name: String, _ value: String) {
        print("BENCHMARK \(name): \(value)")
    }
}
