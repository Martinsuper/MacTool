//
// CrashLoopSupervisor.swift
// MacTool 插件平台 · PlatformServices 模块 · Diagnostics
//
// 崩溃计数与连续崩溃暂停/恢复（Crash-Loop Breaker，T28）：
// - 滑动窗口内连续非干净退场（信号/超时强杀）达到阈值 K →
//   `pausedCrashLoop`，拒绝后续激活与调度，直到显式
//   `resumeAfterCrashPause` 或重置；窗口外过期崩溃不触发；
// - 一次稳定成功运行清空连续计数（已暂停状态仍需显式恢复放行）；
// - 原生残留 → `quarantinedNativeResidual` 隔离，禁止经由 crash-loop
//   恢复放行，仅宿主重启清除路径可清；
// - 外部进程故障边界可独立杀进程并经显式恢复重新激活。
//

import Foundation
import PluginSDK

/// 连续崩溃熔断器：按插件 ID 独立计数，线程安全。
public final class CrashLoopSupervisor: @unchecked Sendable {
    /// 熔断策略（窗口与阈值）。
    public let policy: CrashLoopPolicy

    private struct PluginHealthRecord {
        var generation: GenerationID?
        var state: PluginHealthState = .unknown
        var crashTimestamps: [Int64] = []
        var lastExitReason: ProcessExitReason?
        var lastResiduals: [ResourceResidualSummary] = []
        var boundary: FaultBoundary?
        var updatedAtMilliseconds: Int64 = 0
    }

    private let clock: any DiagnosticsClock
    private let lock = NSLock()
    private var records: [PluginID: PluginHealthRecord] = [:]

    /// 公开构造：策略与时钟可注入（测试使用虚拟时钟）。
    public init(
        policy: CrashLoopPolicy = .standard,
        clock: any DiagnosticsClock = SystemDiagnosticsClock()
    ) {
        self.policy = policy
        self.clock = clock
    }

    // MARK: - 退出记录与健康治理

    /// 记录一次进程/代次退出并返回更新后的健康快照。
    ///
    /// - 原生边界且残留非空：进入原生残留隔离（优先于崩溃计数）；
    /// - 非干净退场：在滑动窗口内计数，达到阈值进入崩溃暂停；
    /// - 干净退出：不计数，已暂停状态不被干净退出自动放行。
    @discardableResult
    public func recordExit(
        pluginID: PluginID,
        generation: GenerationID? = nil,
        reason: ProcessExitReason,
        boundary: FaultBoundary,
        residuals: [ResourceResidualSummary] = []
    ) -> PluginHealthSnapshot {
        let now = clock.nowMilliseconds()
        lock.lock()
        defer { lock.unlock() }
        var record = records[pluginID] ?? PluginHealthRecord()
        record.generation = generation ?? record.generation
        record.lastExitReason = reason
        record.lastResiduals = residuals
        record.boundary = boundary
        record.updatedAtMilliseconds = now

        if record.state == .quarantinedNativeResidual {
            // 已隔离：保持隔离，仅刷新最近退出与残留观测。
        } else if boundary.isNative && totalResidualCount(residuals) > 0 {
            record.state = .quarantinedNativeResidual
            record.crashTimestamps = []
        } else if reason.isNonClean {
            record.crashTimestamps.append(now)
            pruneExpiredLocked(&record, now: now)
            if record.crashTimestamps.count >= policy.threshold {
                record.state = .pausedCrashLoop
            } else if record.state != .pausedCrashLoop {
                record.state = .healthy
            }
        } else if record.state != .pausedCrashLoop {
            record.state = .healthy
        }

        records[pluginID] = record
        return snapshotLocked(pluginID: pluginID, record: record, now: now)
    }

    /// 记录一次稳定成功运行：清空窗口内连续崩溃计数。
    ///
    /// 已暂停状态不会被成功记录自动放行（仍需显式恢复），
    /// 原生隔离状态同样不受影响。
    @discardableResult
    public func recordStableSuccess(
        pluginID: PluginID,
        generation: GenerationID? = nil
    ) -> PluginHealthSnapshot {
        let now = clock.nowMilliseconds()
        lock.lock()
        defer { lock.unlock() }
        var record = records[pluginID] ?? PluginHealthRecord()
        record.generation = generation ?? record.generation
        record.updatedAtMilliseconds = now
        record.crashTimestamps = []
        if record.state != .pausedCrashLoop
            && record.state != .quarantinedNativeResidual {
            record.state = .healthy
        }
        records[pluginID] = record
        return snapshotLocked(pluginID: pluginID, record: record, now: now)
    }

    // MARK: - 激活门禁

    /// 是否允许激活/调度：崩溃暂停与原生隔离均拒绝。
    public func canActivate(pluginID: PluginID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let record = records[pluginID] else { return true }
        return record.state != .pausedCrashLoop
            && record.state != .quarantinedNativeResidual
    }

    /// 激活门禁断言：不可激活时抛 `invalidState`（消息不含正文/密钥）。
    public func assertCanActivate(pluginID: PluginID) throws {
        lock.lock()
        let state = records[pluginID]?.state
        lock.unlock()
        switch state {
        case .pausedCrashLoop:
            throw PluginError.invalidState(
                "插件 \(pluginID.rawValue) 因连续崩溃已暂停，"
                    + "需显式恢复后才能激活"
            )
        case .quarantinedNativeResidual:
            throw PluginError.invalidState(
                "插件 \(pluginID.rawValue) 存在原生残留并已隔离，"
                    + "需宿主重启后才能激活"
            )
        case .unknown, .healthy, nil:
            return
        }
    }

    // MARK: - 恢复与重置

    /// 显式恢复：仅解除崩溃暂停并清空窗口计数；返回是否实际解除暂停。
    ///
    /// 原生残留隔离不可经此放行（返回 false），仅宿主重启可清。
    @discardableResult
    public func resumeAfterCrashPause(pluginID: PluginID) -> Bool {
        let now = clock.nowMilliseconds()
        lock.lock()
        defer { lock.unlock() }
        guard var record = records[pluginID],
            record.state == .pausedCrashLoop else {
            return false
        }
        record.state = .healthy
        record.crashTimestamps = []
        record.updatedAtMilliseconds = now
        records[pluginID] = record
        return true
    }

    /// 重置崩溃计数：清空窗口计数并解除崩溃暂停（不解除原生隔离）。
    ///
    /// 返回是否对已存在记录执行了重置；原生隔离状态返回 false。
    @discardableResult
    public func resetCrashLoop(pluginID: PluginID) -> Bool {
        let now = clock.nowMilliseconds()
        lock.lock()
        defer { lock.unlock() }
        guard var record = records[pluginID],
            record.state != .quarantinedNativeResidual else {
            return false
        }
        record.crashTimestamps = []
        if record.state == .pausedCrashLoop {
            record.state = .healthy
        }
        record.updatedAtMilliseconds = now
        records[pluginID] = record
        return true
    }

    /// 宿主重启后清除原生残留隔离（唯一合法清除路径）。
    ///
    /// 模拟宿主重启：状态回到未观测、残留与崩溃计数清空；
    /// 非隔离状态返回 false。
    @discardableResult
    public func clearQuarantineForHostRestart(pluginID: PluginID) -> Bool {
        let now = clock.nowMilliseconds()
        lock.lock()
        defer { lock.unlock() }
        guard var record = records[pluginID],
            record.state == .quarantinedNativeResidual else {
            return false
        }
        record.state = .unknown
        record.crashTimestamps = []
        record.lastResiduals = []
        record.lastExitReason = nil
        record.generation = nil
        record.updatedAtMilliseconds = now
        records[pluginID] = record
        return true
    }

    // MARK: - 快照查询

    /// 插件健康快照（未观测插件返回 unknown 快照）。
    public func health(for pluginID: PluginID) -> PluginHealthSnapshot {
        let now = clock.nowMilliseconds()
        lock.lock()
        defer { lock.unlock() }
        guard var record = records[pluginID] else {
            return PluginHealthSnapshot(
                pluginID: pluginID, state: .unknown,
                updatedAtMilliseconds: now
            )
        }
        pruneExpiredLocked(&record, now: now)
        records[pluginID] = record
        return snapshotLocked(pluginID: pluginID, record: record, now: now)
    }

    /// 当前滑动窗口内的连续非干净退场计数（过期自动修剪）。
    public func crashCountInCurrentWindow(pluginID: PluginID) -> Int {
        health(for: pluginID).crashCountInWindow
    }

    /// 已被观测过的插件 ID（按原始 ID 排序）。
    public func knownPluginIDs() -> [PluginID] {
        lock.lock()
        defer { lock.unlock() }
        return records.keys.sorted { $0.rawValue < $1.rawValue }
    }

    // MARK: - 内部实现

    /// 滑动窗口修剪：距今 ≥ 窗口长度的崩溃视为过期。
    private func pruneExpiredLocked(_ record: inout PluginHealthRecord, now: Int64) {
        record.crashTimestamps = record.crashTimestamps.filter {
            now - $0 < policy.windowMilliseconds
        }
    }

    private func snapshotLocked(
        pluginID: PluginID, record: PluginHealthRecord, now: Int64
    ) -> PluginHealthSnapshot {
        PluginHealthSnapshot(
            pluginID: pluginID,
            generation: record.generation,
            state: record.state,
            crashCountInWindow: record.crashTimestamps.count,
            lastExitReason: record.lastExitReason,
            lastResiduals: record.lastResiduals,
            boundary: record.boundary,
            updatedAtMilliseconds: record.updatedAtMilliseconds == 0
                ? now : record.updatedAtMilliseconds
        )
    }

    private func totalResidualCount(_ residuals: [ResourceResidualSummary]) -> Int64 {
        residuals.reduce(Int64(0)) { $0 + $1.count }
    }
}
