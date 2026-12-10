//
// PlatformDiagnosticsHealthTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T28 诊断与健康治理单元测试：
// - 时间线定位 PluginID/GenerationID、起止耗时与环形有界覆盖；
// - 脱敏核验：Bearer/sk-/token=/AKIA/私钥等故意传入错误文本后，
//   时间线与 RedactedDiagnosticsReport 绝不出现明文密钥；
// - 连续崩溃暂停/恢复：VirtualClock 窗口内 K 次非干净退场暂停、
//   窗口外过期不误暂停、显式 resume 恢复、稳定成功重置计数；
// - 故障边界：外部进程故障可恢复，原生残留隔离不可被普通 resume
//   绕过（仅宿主重启清除）；ResourceCounter 归零。
// 全部时间由 VirtualClock 推进，严禁真实 Task.sleep。
//

import CoreTypes
import Foundation
import PlatformServices
import PluginSDK
import XCTest

/// VirtualClock 适配器：把 TestKit 虚拟时钟注入诊断时钟协议。
final class VirtualDiagnosticsClock: DiagnosticsClock, @unchecked Sendable {
    private let virtualClock: VirtualClock

    init(_ virtualClock: VirtualClock) {
        self.virtualClock = virtualClock
    }

    func nowMilliseconds() -> Int64 {
        virtualClock.currentMilliseconds
    }
}

final class PlatformDiagnosticsHealthTests: XCTestCase {
    // MARK: - 夹具

    private func makePluginID(_ raw: String = "com.example.diag-a") throws -> PluginID {
        try PluginID(raw)
    }

    private func makeGeneration(_ raw: String) throws -> GenerationID {
        try GenerationID(raw)
    }

    private func makeOperation(_ raw: String) throws -> OperationID {
        try OperationID(raw)
    }

    private func residual(_ kind: String, _ count: Int64) throws -> ResourceResidualSummary {
        try ResourceResidualSummary(
            json: .object([
                "kind": .string(kind),
                "count": .number(.int(count))
            ]),
            path: .root
        )
    }

    private func makeCenter(
        clock: VirtualClock,
        capacity: Int = 512,
        windowMilliseconds: Int64 = 1_000,
        threshold: Int = 3
    ) -> PluginDiagnosticsCenter {
        PluginDiagnosticsCenter(
            clock: VirtualDiagnosticsClock(clock),
            timelineCapacity: capacity,
            crashLoopPolicy: CrashLoopPolicy(
                windowMilliseconds: windowMilliseconds, threshold: threshold
            )
        )
    }

    /// 模拟一次“运行到崩溃”：任务租约在崩溃时由测试侧核销。
    private func simulateCrash(
        _ center: PluginDiagnosticsCenter,
        counter: ResourceCounter,
        pluginID: PluginID,
        generation: GenerationID,
        boundary: FaultBoundary = .externalProcess,
        residuals: [ResourceResidualSummary] = [],
        identifier: String
    ) -> PluginHealthSnapshot {
        counter.acquire(.task, identifier: identifier)
        let snapshot = center.recordProcessExit(
            pluginID: pluginID,
            generation: generation,
            reason: .signalled(11),
            boundary: boundary,
            residuals: residuals
        )
        counter.release(.task, identifier: identifier)
        return snapshot
    }

    // MARK: - 时间线定位、耗时与环形有界

    func testTimelineLocatesPluginAndGenerationWithDuration() throws {
        let clock = VirtualClock(startingAtMilliseconds: 100)
        let counter = ResourceCounter()
        let store = PluginTimelineStore(capacity: 16, clock: VirtualDiagnosticsClock(clock))
        let pluginA = try makePluginID()
        let pluginB = try makePluginID("com.example.diag-b")
        let generationA = try makeGeneration("gen-a")
        let generationB = try makeGeneration("gen-b")

        counter.acquire(.task, identifier: "diag-op")
        let started = store.recordStarted(
            pluginID: pluginA, generation: generationA,
            operationID: try makeOperation("op-1"),
            methodName: "command.execute", boundary: .nativeInProcess
        )
        XCTAssertTrue(started.isInFlight)
        XCTAssertEqual(started.startedAtMilliseconds, 100)

        clock.advance(byMilliseconds: 30)
        let finished = store.finish(sequence: started.sequence, outcome: .succeeded)
        counter.release(.task, identifier: "diag-op")

        XCTAssertEqual(finished?.durationMilliseconds, 30)
        XCTAssertEqual(finished?.outcome, .succeeded)
        XCTAssertEqual(store.event(withSequence: started.sequence)?.outcome, .succeeded)

        _ = store.recordSucceeded(
            pluginID: pluginB, generation: generationB,
            methodName: "service.invoke", boundary: .externalProcess
        )
        _ = store.recordSucceeded(
            pluginID: pluginA, generation: generationA,
            methodName: "plugin.health", boundary: .nativeInProcess
        )

        XCTAssertEqual(store.events(for: pluginA).count, 2)
        XCTAssertEqual(store.events(for: pluginB).count, 1)
        let scoped = store.events(for: pluginA, generation: generationA)
        XCTAssertEqual(scoped.map(\.sequence), [started.sequence, 3])
        XCTAssertTrue(store.events(for: pluginA, generation: generationB).isEmpty)
        assertNoLeaks(counter, "时间线定位测试")
    }

    func testTimelineRingBufferIsBoundedAndOverwritesOldest() throws {
        let clock = VirtualClock()
        let store = PluginTimelineStore(capacity: 4, clock: VirtualDiagnosticsClock(clock))
        let pluginA = try makePluginID()
        let pluginB = try makePluginID("com.example.diag-b")
        let generation = try makeGeneration("gen-ring")

        for index in 1...10 {
            _ = store.recordCompleted(
                pluginID: index % 2 == 0 ? pluginA : pluginB,
                generation: generation,
                methodName: "command.execute",
                boundary: .externalProcess,
                outcome: .succeeded
            )
        }

        XCTAssertEqual(store.capacity, 4)
        XCTAssertEqual(store.count, 4)
        XCTAssertEqual(store.allEvents().map(\.sequence), [7, 8, 9, 10])
        XCTAssertNil(store.event(withSequence: 1))
        XCTAssertEqual(store.events(for: pluginA).map(\.sequence), [8, 10])
        XCTAssertEqual(store.events(for: pluginB).map(\.sequence), [7, 9])
        XCTAssertEqual(store.recentEvents(limit: 2).map(\.sequence), [9, 10])
    }

    func testTimelineFinishOfEvictedSequenceReturnsNil() throws {
        let clock = VirtualClock()
        let store = PluginTimelineStore(capacity: 2, clock: VirtualDiagnosticsClock(clock))
        let plugin = try makePluginID()
        let generation = try makeGeneration("gen-evict")

        let started = store.recordStarted(
            pluginID: plugin, generation: generation,
            methodName: "command.execute", boundary: .externalProcess
        )
        _ = store.recordCompleted(
            pluginID: plugin, generation: generation,
            methodName: "command.execute", boundary: .externalProcess,
            outcome: .succeeded
        )
        _ = store.recordCompleted(
            pluginID: plugin, generation: generation,
            methodName: "command.execute", boundary: .externalProcess,
            outcome: .succeeded
        )

        XCTAssertNil(store.finish(sequence: started.sequence, outcome: .failed))
        XCTAssertNil(store.event(withSequence: started.sequence))
        XCTAssertEqual(store.count, 2)
    }

    // MARK: - 脱敏

    func testRedactorMasksBearerSkTokenAwsAndPrivateKey() {
        let bearer = DiagnosticsRedactor.redact("Authorization: Bearer secret123")
        XCTAssertFalse(bearer.contains("secret123"))
        XCTAssertTrue(bearer.contains("[REDACTED]"))

        let sk = DiagnosticsRedactor.redact("failed with sk-abcdef1234567890 here")
        XCTAssertFalse(sk.contains("sk-abcdef1234567890"))

        let token = DiagnosticsRedactor.redact("token=tokZZZ999999 end")
        XCTAssertFalse(token.contains("tokZZZ999999"))
        XCTAssertTrue(token.contains("token="))

        let apiKey = DiagnosticsRedactor.redact("apiKey: hunter2pw")
        XCTAssertFalse(apiKey.contains("hunter2pw"))

        let password = DiagnosticsRedactor.redact("\"password\": \"hunter2pw\"")
        XCTAssertFalse(password.contains("hunter2pw"))

        let aws = DiagnosticsRedactor.redact("aws AKIAIOSFODNN7EXAMPLE leaked")
        XCTAssertFalse(aws.contains("AKIAIOSFODNN7EXAMPLE"))

        let url = DiagnosticsRedactor.redact("https://user:p4ssw0rd@api.example.com/x")
        XCTAssertFalse(url.contains("p4ssw0rd"))

        let keyBlock = DiagnosticsRedactor.redact(
            "-----BEGIN PRIVATE KEY-----\nMIIsecretbody123\n-----END PRIVATE KEY-----"
        )
        XCTAssertFalse(keyBlock.contains("MIIsecretbody123"))
        XCTAssertFalse(keyBlock.contains("PRIVATE KEY"))
    }

    func testTimelineAndReportNeverExposeSecrets() throws {
        let clock = VirtualClock()
        let center = makeCenter(clock: clock)
        let plugin = try makePluginID()
        let generation = try makeGeneration("gen-secret")
        let secrets = [
            "secret123", "sk-abcdef1234567890", "tokZZZ999999",
            "hunter2pw", "AKIAIOSFODNN7EXAMPLE", "MIIsecretbody123"
        ]
        let error = PluginError.businessFailure(
            "boom Bearer secret123 sk-abcdef1234567890 token=tokZZZ999999 "
                + "password=hunter2pw AKIAIOSFODNN7EXAMPLE "
                + "-----BEGIN PRIVATE KEY----- MIIsecretbody123 "
                + "-----END PRIVATE KEY-----"
        )

        let event = center.recordFailure(
            pluginID: plugin, generation: generation,
            operationID: try makeOperation("op-secret"),
            methodName: "command.execute", boundary: .externalProcess,
            error: error
        )
        XCTAssertEqual(event.outcome, .failed)
        XCTAssertEqual(event.errorKind, "businessFailure")
        for secret in secrets {
            XCTAssertFalse(event.summary?.contains(secret) ?? true, secret)
        }

        _ = center.recordProcessExit(
            pluginID: plugin, generation: generation,
            reason: .signalled(11), boundary: .externalProcess,
            summary: "exit Bearer secret123 token=tokZZZ999999"
        )

        let report = center.diagnosticsReport(for: plugin)
        let combined = report.textReport + "\n"
            + String(
                decoding: try JSONEncoder().encode(report.jsonRepresentation),
                as: UTF8.self
            )
        for secret in secrets {
            XCTAssertFalse(combined.contains(secret), secret)
        }
        XCTAssertFalse(combined.contains("MIIsecretbody123"))
        XCTAssertTrue(combined.contains("[REDACTED]"))
        XCTAssertTrue(
            report.recentEvents.allSatisfy { ($0.summary ?? "").contains("[REDACTED]") || $0.summary == nil }
        )
    }

    // MARK: - 连续崩溃暂停与恢复

    func testCrashLoopPausesAtThresholdWithinWindowAndResumeRestores() throws {
        let clock = VirtualClock()
        let counter = ResourceCounter()
        let center = makeCenter(clock: clock)
        let plugin = try makePluginID()
        let generation = try makeGeneration("gen-crash")

        _ = simulateCrash(
            center, counter: counter, pluginID: plugin, generation: generation,
            identifier: "run-1"
        )
        clock.advance(byMilliseconds: 100)
        _ = simulateCrash(
            center, counter: counter, pluginID: plugin, generation: generation,
            identifier: "run-2"
        )
        XCTAssertTrue(center.canActivate(pluginID: plugin))

        clock.advance(byMilliseconds: 100)
        let paused = simulateCrash(
            center, counter: counter, pluginID: plugin, generation: generation,
            identifier: "run-3"
        )
        XCTAssertEqual(paused.state, .pausedCrashLoop)
        XCTAssertEqual(paused.crashCountInWindow, 3)
        XCTAssertEqual(paused.lastExitReason, .signalled(11))
        XCTAssertFalse(center.canActivate(pluginID: plugin))
        XCTAssertThrowsError(try center.crashLoopSupervisor.assertCanActivate(pluginID: plugin)) { error in
            guard let pluginError = error as? PluginError else {
                return XCTFail("应为 PluginError：\(error)")
            }
            XCTAssertEqual(pluginError.kind, .invalidState)
        }

        clock.advance(byMilliseconds: 50)
        let stillPaused = simulateCrash(
            center, counter: counter, pluginID: plugin, generation: generation,
            identifier: "run-4"
        )
        XCTAssertEqual(stillPaused.state, .pausedCrashLoop)

        XCTAssertTrue(center.resumeAfterCrashPause(pluginID: plugin))
        XCTAssertTrue(center.canActivate(pluginID: plugin))
        XCTAssertEqual(
            center.crashLoopSupervisor.health(for: plugin).crashCountInWindow, 0
        )
        XCTAssertFalse(center.resumeAfterCrashPause(pluginID: plugin))

        _ = center.recordStableSuccess(pluginID: plugin, generation: generation)
        let afterResume = simulateCrash(
            center, counter: counter, pluginID: plugin, generation: generation,
            identifier: "run-5"
        )
        XCTAssertEqual(afterResume.state, .healthy)
        XCTAssertEqual(afterResume.crashCountInWindow, 1)
        assertNoLeaks(counter, "崩溃暂停恢复测试")
    }

    func testCrashesOutsideWindowDoNotPause() throws {
        let clock = VirtualClock()
        let counter = ResourceCounter()
        let center = makeCenter(clock: clock)
        let plugin = try makePluginID()
        let generation = try makeGeneration("gen-window")

        _ = simulateCrash(
            center, counter: counter, pluginID: plugin, generation: generation,
            identifier: "w-1"
        )
        clock.advance(byMilliseconds: 1_500)
        let second = simulateCrash(
            center, counter: counter, pluginID: plugin, generation: generation,
            identifier: "w-2"
        )
        XCTAssertEqual(second.crashCountInWindow, 1)
        XCTAssertEqual(second.state, .healthy)
        XCTAssertTrue(center.canActivate(pluginID: plugin))

        clock.advance(byMilliseconds: 1_500)
        let third = simulateCrash(
            center, counter: counter, pluginID: plugin, generation: generation,
            identifier: "w-3"
        )
        XCTAssertEqual(third.crashCountInWindow, 1)
        XCTAssertTrue(center.canActivate(pluginID: plugin))
        assertNoLeaks(counter, "窗口外崩溃测试")
    }

    func testStableSuccessResetsConsecutiveCrashCount() throws {
        let clock = VirtualClock()
        let counter = ResourceCounter()
        let center = makeCenter(clock: clock)
        let plugin = try makePluginID()
        let generation = try makeGeneration("gen-stable")

        _ = simulateCrash(
            center, counter: counter, pluginID: plugin, generation: generation,
            identifier: "s-1"
        )
        clock.advance(byMilliseconds: 900)
        let second = simulateCrash(
            center, counter: counter, pluginID: plugin, generation: generation,
            identifier: "s-2"
        )
        XCTAssertEqual(second.crashCountInWindow, 2)

        let reset = center.recordStableSuccess(pluginID: plugin, generation: generation)
        XCTAssertEqual(reset.crashCountInWindow, 0)
        XCTAssertEqual(reset.state, .healthy)

        // 无重置时这一次将是窗口内第 3 次崩溃；重置后仅为第 1 次。
        let firstAfterReset = simulateCrash(
            center, counter: counter, pluginID: plugin, generation: generation,
            identifier: "s-3"
        )
        XCTAssertEqual(firstAfterReset.crashCountInWindow, 1)
        XCTAssertTrue(center.canActivate(pluginID: plugin))

        clock.advance(byMilliseconds: 50)
        _ = simulateCrash(
            center, counter: counter, pluginID: plugin, generation: generation,
            identifier: "s-4"
        )
        clock.advance(byMilliseconds: 10)
        let paused = simulateCrash(
            center, counter: counter, pluginID: plugin, generation: generation,
            identifier: "s-5"
        )
        XCTAssertEqual(paused.state, .pausedCrashLoop)
        assertNoLeaks(counter, "稳定成功重置测试")
    }

    // MARK: - 故障边界：外部可恢复 vs 原生残留隔离

    func testExternalBoundaryRecoverableAndNativeResidualQuarantined() throws {
        let clock = VirtualClock()
        let counter = ResourceCounter()
        let center = makeCenter(clock: clock)
        let external = try makePluginID("com.example.diag-ext")
        let native = try makePluginID("com.example.diag-nat")
        let externalGeneration = try makeGeneration("gen-ext")
        let nativeGeneration = try makeGeneration("gen-nat")

        // 外部进程故障：残留存在但可独立处置、经恢复重新激活。
        let externalSnapshot = simulateCrash(
            center, counter: counter, pluginID: external,
            generation: externalGeneration, boundary: .externalProcess,
            residuals: [try residual("lease", 2), try residual("task", 1)],
            identifier: "ext-1"
        )
        XCTAssertEqual(externalSnapshot.state, .healthy)
        XCTAssertEqual(externalSnapshot.boundary, .externalProcess)
        XCTAssertEqual(externalSnapshot.totalResidualCount, 3)
        XCTAssertTrue(center.canActivate(pluginID: external))

        let externalReport = center.diagnosticsReport(for: external)
        XCTAssertEqual(externalReport.healthState, .healthy)
        XCTAssertEqual(externalReport.generation, externalGeneration)
        XCTAssertEqual(externalReport.lastExitReason, .signalled(11))
        XCTAssertEqual(externalReport.boundary, .externalProcess)
        XCTAssertEqual(externalReport.totalResidualCount, 3)

        clock.advance(byMilliseconds: 10)
        _ = simulateCrash(
            center, counter: counter, pluginID: external,
            generation: externalGeneration, identifier: "ext-2"
        )
        clock.advance(byMilliseconds: 10)
        let externalPaused = simulateCrash(
            center, counter: counter, pluginID: external,
            generation: externalGeneration, identifier: "ext-3"
        )
        XCTAssertEqual(externalPaused.state, .pausedCrashLoop)
        XCTAssertFalse(center.canActivate(pluginID: external))
        XCTAssertTrue(center.resumeAfterCrashPause(pluginID: external))
        XCTAssertTrue(center.canActivate(pluginID: external))

        // 原生残留：即使干净退出也隔离，且普通恢复不可绕过。
        counter.acquire(.task, identifier: "nat-1")
        let nativeSnapshot = center.recordProcessExit(
            pluginID: native,
            generation: nativeGeneration,
            reason: .cleanExit,
            boundary: .nativeInProcess,
            residuals: [try residual("listener", 1)]
        )
        counter.release(.task, identifier: "nat-1")
        XCTAssertEqual(nativeSnapshot.state, .quarantinedNativeResidual)
        XCTAssertEqual(nativeSnapshot.totalResidualCount, 1)
        XCTAssertFalse(center.canActivate(pluginID: native))
        XCTAssertFalse(center.resumeAfterCrashPause(pluginID: native))
        XCTAssertFalse(center.crashLoopSupervisor.resetCrashLoop(pluginID: native))
        XCTAssertFalse(center.canActivate(pluginID: native))

        let nativeReport = center.diagnosticsReport(for: native)
        XCTAssertEqual(nativeReport.healthState, .quarantinedNativeResidual)
        XCTAssertEqual(nativeReport.boundary, .nativeInProcess)
        XCTAssertEqual(nativeReport.totalResidualCount, 1)
        XCTAssertTrue(nativeReport.textReport.contains("quarantinedNativeResidual"))

        // 仅宿主重启路径可清除隔离。
        XCTAssertTrue(center.clearQuarantineForHostRestart(pluginID: native))
        XCTAssertTrue(center.canActivate(pluginID: native))
        XCTAssertEqual(
            center.crashLoopSupervisor.health(for: native).state, .unknown
        )
        assertNoLeaks(counter, "故障边界测试")
    }

    // MARK: - 报告可定位性与系统时钟冒烟

    func testReportLocatesPluginGenerationHealthExitAndResiduals() throws {
        let clock = VirtualClock(startingAtMilliseconds: 5_000)
        let center = makeCenter(clock: clock)
        let plugin = try makePluginID("com.example.diag-report")
        let generation = try makeGeneration("gen-report")

        _ = center.recordProcessExit(
            pluginID: plugin, generation: generation,
            reason: .timeoutKilled, boundary: .externalProcess,
            residuals: [try residual("window", 2)]
        )

        let report = center.diagnosticsReport(for: plugin)
        XCTAssertEqual(report.pluginID, plugin)
        XCTAssertEqual(report.generation, generation)
        XCTAssertEqual(report.lastExitReason, .timeoutKilled)
        XCTAssertEqual(report.totalResidualCount, 2)
        XCTAssertEqual(report.generatedAtMilliseconds, 5_000)
        XCTAssertTrue(report.textReport.contains(plugin.rawValue))
        XCTAssertTrue(report.textReport.contains(generation.rawValue))
        XCTAssertTrue(report.textReport.contains("timeoutKilled"))
        XCTAssertEqual(report.jsonRepresentation["pluginID"], .string(plugin.rawValue))
        XCTAssertEqual(report.jsonRepresentation["healthState"], .string(report.healthState.rawValue))
    }

    func testSystemDiagnosticsClockIsMonotonic() {
        let systemClock = SystemDiagnosticsClock()
        let first = systemClock.nowMilliseconds()
        let second = systemClock.nowMilliseconds()
        XCTAssertGreaterThan(first, 0)
        XCTAssertGreaterThanOrEqual(second, first)
    }
}
