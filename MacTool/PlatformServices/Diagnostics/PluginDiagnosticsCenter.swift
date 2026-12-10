//
// PluginDiagnosticsCenter.swift
// MacTool 插件平台 · PlatformServices 模块 · Diagnostics
//
// 诊断中心门面与脱敏报告（T28）：
// - 聚合时间线（PluginTimelineStore）与崩溃熔断（CrashLoopSupervisor），
//   统一注入同一个可注入单调时钟；
// - 结构化 RedactedDiagnosticsReport 可直接定位插件、运行代次、健康态、
//   最近退出原因与残留计数，Text/JSONValue 双形态，绝不含正文与密钥；
// - 进程退出同时记入时间线与熔断器：原生残留隔离优先于崩溃暂停，
//   外部故障边界经显式恢复即可重新激活。
//

import Foundation
import PluginSDK

/// 脱敏诊断报告：单插件的结构化健康与时间线摘要。
public struct RedactedDiagnosticsReport: Sendable, Hashable {
    /// 插件命名空间 ID。
    public let pluginID: PluginID
    /// 最近观测到的运行代次。
    public let generation: GenerationID?
    /// 健康状态。
    public let healthState: PluginHealthState
    /// 最近退出原因。
    public let lastExitReason: ProcessExitReason?
    /// 最近观测的故障边界。
    public let boundary: FaultBoundary?
    /// 当前窗口内连续非干净退场计数。
    public let crashCountInWindow: Int
    /// 最近观测的资源残留（仅种类与数量）。
    public let lastResiduals: [ResourceResidualSummary]
    /// 最近时间线事件（时间顺序，已脱敏，上限由诊断中心控制）。
    public let recentEvents: [DiagnosticTimelineEvent]
    /// 报告生成时刻（单调毫秒）。
    public let generatedAtMilliseconds: Int64

    /// 残留总数。
    public var totalResidualCount: Int64 {
        lastResiduals.reduce(Int64(0)) { $0 + $1.count }
    }

    /// 公开构造。
    public init(
        pluginID: PluginID,
        generation: GenerationID?,
        healthState: PluginHealthState,
        lastExitReason: ProcessExitReason?,
        boundary: FaultBoundary?,
        crashCountInWindow: Int,
        lastResiduals: [ResourceResidualSummary],
        recentEvents: [DiagnosticTimelineEvent],
        generatedAtMilliseconds: Int64
    ) {
        self.pluginID = pluginID
        self.generation = generation
        self.healthState = healthState
        self.lastExitReason = lastExitReason
        self.boundary = boundary
        self.crashCountInWindow = crashCountInWindow
        self.lastResiduals = lastResiduals
        self.recentEvents = recentEvents
        self.generatedAtMilliseconds = generatedAtMilliseconds
    }

    /// 人类可读脱敏文本报告（摘要字段再次经过脱敏器防御）。
    public var textReport: String {
        var lines: [String] = [
            "MacTool 脱敏诊断报告",
            "pluginID: \(pluginID.rawValue)",
            "generation: \(generation?.rawValue ?? "-")",
            "healthState: \(healthState.rawValue)",
            "boundary: \(boundary?.rawValue ?? "-")",
            "lastExitReason: \(lastExitReason?.codeName ?? "-")",
            "crashCountInWindow: \(crashCountInWindow)",
            "totalResidualCount: \(totalResidualCount)",
            "generatedAtMs: \(generatedAtMilliseconds)"
        ]
        if !lastResiduals.isEmpty {
            let summary = lastResiduals
                .map { "\($0.kind)×\($0.count)" }
                .joined(separator: ", ")
            lines.append("residuals: \(summary)")
        }
        lines.append("recentEvents:")
        if recentEvents.isEmpty {
            lines.append("  (none)")
        } else {
            for event in recentEvents {
                lines.append("  \(eventLine(event))")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// 结构化 JSON 形态（JSONValue），不含正文与密钥字段。
    public var jsonRepresentation: JSONValue {
        let object: [String: JSONValue] = [
            "pluginID": .string(pluginID.rawValue),
            "generation": generation.map { JSONValue.string($0.rawValue) } ?? .null,
            "healthState": .string(healthState.rawValue),
            "boundary": boundary.map { JSONValue.string($0.rawValue) } ?? .null,
            "lastExitReason": lastExitReason.map { JSONValue.string($0.codeName) } ?? .null,
            "lastExitSignal": lastExitReason?.signalNumber.map {
                JSONValue.number(.int(Int64($0)))
            } ?? .null,
            "crashCountInWindow": .number(.int(Int64(crashCountInWindow))),
            "totalResidualCount": .number(.int(totalResidualCount)),
            "generatedAtMs": .number(.int(generatedAtMilliseconds)),
            "residuals": .array(lastResiduals.map { residual in
                .object([
                    "kind": .string(residual.kind),
                    "count": .number(.int(residual.count))
                ])
            }),
            "recentEvents": .array(recentEvents.map(eventJSON))
        ]
        return .object(object)
    }

    private func eventLine(_ event: DiagnosticTimelineEvent) -> String {
        let outcome = event.outcome?.rawValue ?? "inFlight"
        let errorKind = event.errorKind ?? "-"
        let duration = event.durationMilliseconds.map(String.init) ?? "-"
        let summary = DiagnosticsRedactor.redactSummary(event.summary ?? "")
        return "[seq=\(event.sequence)] method=\(event.methodName) "
            + "generation=\(event.generation?.rawValue ?? "-") "
            + "operation=\(event.operationID?.rawValue ?? "-") "
            + "outcome=\(outcome) errorKind=\(errorKind) durationMs=\(duration)"
            + (summary.isEmpty ? "" : " summary=\(summary)")
    }

    private func eventJSON(_ event: DiagnosticTimelineEvent) -> JSONValue {
        .object([
            "sequence": .number(.int(event.sequence)),
            "pluginID": .string(event.pluginID.rawValue),
            "generation": event.generation.map { JSONValue.string($0.rawValue) } ?? .null,
            "operationID": event.operationID.map { JSONValue.string($0.rawValue) } ?? .null,
            "method": .string(event.methodName),
            "boundary": .string(event.boundary.rawValue),
            "startedAtMs": .number(.int(event.startedAtMilliseconds)),
            "endedAtMs": event.endedAtMilliseconds.map {
                JSONValue.number(.int($0))
            } ?? .null,
            "durationMs": event.durationMilliseconds.map {
                JSONValue.number(.int($0))
            } ?? .null,
            "outcome": event.outcome.map { JSONValue.string($0.rawValue) } ?? .null,
            "errorKind": event.errorKind.map { JSONValue.string($0) } ?? .null,
            "summary": event.summary.map { JSONValue.string($0) } ?? .null
        ])
    }
}

/// 插件诊断中心：时间线与健康治理的统一门面。
public final class PluginDiagnosticsCenter: @unchecked Sendable {
    /// 报告中包含的最近事件上限。
    public static let maximumReportEvents = 50

    /// 操作时间线存储。
    public let timelineStore: PluginTimelineStore
    /// 连续崩溃熔断器。
    public let crashLoopSupervisor: CrashLoopSupervisor

    private let clock: any DiagnosticsClock
    private let lock = NSLock()
    private var knownPluginIDs: Set<PluginID> = []

    /// 公开构造：时间线与熔断器共享同一可注入单调时钟。
    public init(
        clock: any DiagnosticsClock = SystemDiagnosticsClock(),
        timelineCapacity: Int = 512,
        crashLoopPolicy policy: CrashLoopPolicy = .standard
    ) {
        self.clock = clock
        self.timelineStore = PluginTimelineStore(
            capacity: max(1, timelineCapacity), clock: clock
        )
        self.crashLoopSupervisor = CrashLoopSupervisor(policy: policy, clock: clock)
    }

    // MARK: - 时间线透传

    /// 记录操作开始（透传时间线存储）。
    @discardableResult
    public func recordStarted(
        pluginID: PluginID,
        generation: GenerationID? = nil,
        operationID: OperationID? = nil,
        methodName: String,
        boundary: FaultBoundary
    ) -> DiagnosticTimelineEvent {
        track(pluginID)
        return timelineStore.recordStarted(
            pluginID: pluginID, generation: generation,
            operationID: operationID, methodName: methodName, boundary: boundary
        )
    }

    /// 结束先前开始的操作（透传时间线存储）。
    @discardableResult
    public func finish(
        sequence: Int64,
        outcome: DiagnosticOutcome,
        errorKind: String? = nil,
        summary: String? = nil
    ) -> DiagnosticTimelineEvent? {
        timelineStore.finish(
            sequence: sequence, outcome: outcome,
            errorKind: errorKind, summary: summary
        )
    }

    /// 记录一次失败操作：错误说明经脱敏后进入时间线。
    @discardableResult
    public func recordFailure(
        pluginID: PluginID,
        generation: GenerationID? = nil,
        operationID: OperationID? = nil,
        methodName: String,
        boundary: FaultBoundary,
        error: PluginError
    ) -> DiagnosticTimelineEvent {
        track(pluginID)
        return timelineStore.recordFailure(
            pluginID: pluginID, generation: generation, operationID: operationID,
            methodName: methodName, boundary: boundary, error: error
        )
    }

    // MARK: - 退出与健康透传

    /// 记录进程/代次退出：同时更新熔断器健康态并写入时间线事件。
    @discardableResult
    public func recordProcessExit(
        pluginID: PluginID,
        generation: GenerationID? = nil,
        reason: ProcessExitReason,
        boundary: FaultBoundary,
        residuals: [ResourceResidualSummary] = [],
        summary: String? = nil
    ) -> PluginHealthSnapshot {
        track(pluginID)
        let snapshot = crashLoopSupervisor.recordExit(
            pluginID: pluginID, generation: generation,
            reason: reason, boundary: boundary, residuals: residuals
        )
        timelineStore.recordCompleted(
            pluginID: pluginID,
            generation: generation ?? snapshot.generation,
            methodName: "plugin.exit",
            boundary: boundary,
            outcome: reason.isClean ? .succeeded : .crashed,
            errorKind: reason.isClean ? nil : reason.codeName,
            summary: summary
        )
        return snapshot
    }

    /// 记录稳定成功运行：清空该插件窗口内连续崩溃计数。
    @discardableResult
    public func recordStableSuccess(
        pluginID: PluginID,
        generation: GenerationID? = nil
    ) -> PluginHealthSnapshot {
        track(pluginID)
        return crashLoopSupervisor.recordStableSuccess(
            pluginID: pluginID, generation: generation
        )
    }

    /// 是否允许激活/调度。
    public func canActivate(pluginID: PluginID) -> Bool {
        crashLoopSupervisor.canActivate(pluginID: pluginID)
    }

    /// 显式恢复崩溃暂停（原生残留隔离不可绕过）。
    @discardableResult
    public func resumeAfterCrashPause(pluginID: PluginID) -> Bool {
        crashLoopSupervisor.resumeAfterCrashPause(pluginID: pluginID)
    }

    /// 宿主重启后清除原生残留隔离（唯一合法清除路径）。
    @discardableResult
    public func clearQuarantineForHostRestart(pluginID: PluginID) -> Bool {
        crashLoopSupervisor.clearQuarantineForHostRestart(pluginID: pluginID)
    }

    // MARK: - 脱敏报告

    /// 生成单插件脱敏诊断报告：定位插件、代次、健康态、退出原因与残留。
    public func diagnosticsReport(for pluginID: PluginID) -> RedactedDiagnosticsReport {
        let snapshot = crashLoopSupervisor.health(for: pluginID)
        let pluginEvents = timelineStore.events(for: pluginID)
        let scopedEvents: [DiagnosticTimelineEvent]
        if let generation = snapshot.generation {
            scopedEvents = pluginEvents.filter { $0.generation == generation }
        } else {
            scopedEvents = pluginEvents
        }
        return RedactedDiagnosticsReport(
            pluginID: pluginID,
            generation: snapshot.generation,
            healthState: snapshot.state,
            lastExitReason: snapshot.lastExitReason,
            boundary: snapshot.boundary,
            crashCountInWindow: snapshot.crashCountInWindow,
            lastResiduals: snapshot.lastResiduals,
            recentEvents: Array(scopedEvents.suffix(Self.maximumReportEvents)),
            generatedAtMilliseconds: clock.nowMilliseconds()
        )
    }

    /// 全部已知插件的脱敏报告（按插件 ID 排序）。
    public func allReports() -> [RedactedDiagnosticsReport] {
        lock.lock()
        let tracked = knownPluginIDs
        lock.unlock()
        var ids = tracked
        ids.formUnion(timelineStore.pluginIDsWithEvents())
        ids.formUnion(crashLoopSupervisor.knownPluginIDs())
        return ids
            .sorted { $0.rawValue < $1.rawValue }
            .map { diagnosticsReport(for: $0) }
    }

    private func track(_ pluginID: PluginID) {
        lock.lock()
        knownPluginIDs.insert(pluginID)
        lock.unlock()
    }
}
