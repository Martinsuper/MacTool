//
// PluginTimelineStore.swift
// MacTool 插件平台 · PlatformServices 模块 · Diagnostics
//
// 操作时间线（T28）：有界环形记录，按 PluginID 与 GenerationID 定位。
// - 固定容量环形缓冲：写满后覆盖最旧事件，绝不无界增长；
// - 事件只含身份、方法名、起止时间、终态、错误类别与已脱敏摘要，
//   结构上不包含命令请求/响应正文字段；任意摘要在写入时强制脱敏；
// - begin/finish 为一对：序号由存储单调分配，finish 回填终态与耗时。
//

import Foundation
import PluginSDK

/// 有界环形诊断时间线：线程安全，可从任意并发域写入与查询。
public final class PluginTimelineStore: @unchecked Sendable {
    /// 方法名最大长度（字符）。
    public static let maximumMethodNameLength = 128
    /// 错误类别最大长度（字符）。
    public static let maximumErrorKindLength = 64
    /// 摘要最大长度（字符，脱敏后截断）。
    public static let maximumSummaryLength = DiagnosticsRedactor.defaultMaximumSummaryLength

    /// 环形缓冲容量（≥1）。
    public let capacity: Int

    private let clock: any DiagnosticsClock
    private let lock = NSLock()
    private var storage: [DiagnosticTimelineEvent?]
    private var writeIndex = 0
    private var storedCount = 0
    private var nextSequence: Int64 = 1

    /// 公开构造：容量收敛到 ≥1；时钟可注入（测试使用虚拟时钟）。
    public init(
        capacity: Int = 512,
        clock: any DiagnosticsClock = SystemDiagnosticsClock()
    ) {
        self.capacity = max(1, capacity)
        self.clock = clock
        self.storage = [DiagnosticTimelineEvent?](
            repeating: nil, count: max(1, capacity)
        )
    }

    /// 当前已存储事件数（不超过容量）。
    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedCount
    }

    // MARK: - 记录

    /// 记录一个操作开始事件并返回回填后的事件（进行中终态为空）。
    @discardableResult
    public func recordStarted(
        pluginID: PluginID,
        generation: GenerationID? = nil,
        operationID: OperationID? = nil,
        methodName: String,
        boundary: FaultBoundary
    ) -> DiagnosticTimelineEvent {
        let now = clock.nowMilliseconds()
        lock.lock()
        defer { lock.unlock() }
        let event = DiagnosticTimelineEvent(
            sequence: allocateSequenceLocked(),
            pluginID: pluginID,
            generation: generation,
            operationID: operationID,
            methodName: sanitizedMethodName(methodName),
            boundary: boundary,
            startedAtMilliseconds: now,
            endedAtMilliseconds: nil,
            outcome: nil,
            errorKind: nil,
            summary: nil
        )
        appendLocked(event)
        return event
    }

    /// 结束先前开始的事件并回填终态、错误类别与脱敏摘要。
    ///
    /// 序号已被环形覆盖（事件已淘汰）时返回 nil，不复活旧事件。
    @discardableResult
    public func finish(
        sequence: Int64,
        outcome: DiagnosticOutcome,
        errorKind: String? = nil,
        summary: String? = nil
    ) -> DiagnosticTimelineEvent? {
        let now = clock.nowMilliseconds()
        lock.lock()
        defer { lock.unlock() }
        guard let index = storage.firstIndex(where: { $0?.sequence == sequence }),
            let existing = storage[index] else {
            return nil
        }
        let updated = DiagnosticTimelineEvent(
            sequence: existing.sequence,
            pluginID: existing.pluginID,
            generation: existing.generation,
            operationID: existing.operationID,
            methodName: existing.methodName,
            boundary: existing.boundary,
            startedAtMilliseconds: existing.startedAtMilliseconds,
            endedAtMilliseconds: now,
            outcome: outcome,
            errorKind: errorKind.map(sanitizedErrorKind),
            summary: summary.map(sanitizedSummary)
        )
        storage[index] = updated
        return updated
    }

    /// 一次性记录已完成事件（起止均为当前单调时刻，耗时为 0 起点）。
    @discardableResult
    public func recordCompleted(
        pluginID: PluginID,
        generation: GenerationID? = nil,
        operationID: OperationID? = nil,
        methodName: String,
        boundary: FaultBoundary,
        outcome: DiagnosticOutcome,
        errorKind: String? = nil,
        summary: String? = nil
    ) -> DiagnosticTimelineEvent {
        let now = clock.nowMilliseconds()
        lock.lock()
        defer { lock.unlock() }
        let event = DiagnosticTimelineEvent(
            sequence: allocateSequenceLocked(),
            pluginID: pluginID,
            generation: generation,
            operationID: operationID,
            methodName: sanitizedMethodName(methodName),
            boundary: boundary,
            startedAtMilliseconds: now,
            endedAtMilliseconds: now,
            outcome: outcome,
            errorKind: errorKind.map(sanitizedErrorKind),
            summary: summary.map(sanitizedSummary)
        )
        appendLocked(event)
        return event
    }

    /// 记录一次成功操作（便捷入口）。
    @discardableResult
    public func recordSucceeded(
        pluginID: PluginID,
        generation: GenerationID? = nil,
        operationID: OperationID? = nil,
        methodName: String,
        boundary: FaultBoundary
    ) -> DiagnosticTimelineEvent {
        recordCompleted(
            pluginID: pluginID, generation: generation, operationID: operationID,
            methodName: methodName, boundary: boundary, outcome: .succeeded
        )
    }

    /// 记录一次失败操作：错误类别取自结构化错误，摘要为脱敏后的
    /// 错误说明（仍无请求/响应正文与密钥）。
    @discardableResult
    public func recordFailure(
        pluginID: PluginID,
        generation: GenerationID? = nil,
        operationID: OperationID? = nil,
        methodName: String,
        boundary: FaultBoundary,
        error: PluginError
    ) -> DiagnosticTimelineEvent {
        recordCompleted(
            pluginID: pluginID, generation: generation, operationID: operationID,
            methodName: methodName, boundary: boundary,
            outcome: DiagnosticOutcome.outcome(for: error),
            errorKind: DiagnosticOutcome.errorCategory(for: error),
            summary: error.message
        )
    }

    // MARK: - 查询（均为时间顺序快照）

    /// 时间线中按序号取单个事件；已被覆盖返回 nil。
    public func event(withSequence sequence: Int64) -> DiagnosticTimelineEvent? {
        lock.lock()
        defer { lock.unlock() }
        return storage.first { $0?.sequence == sequence } ?? nil
    }

    /// 全部仍驻留事件（时间顺序）。
    public func allEvents() -> [DiagnosticTimelineEvent] {
        lock.lock()
        defer { lock.unlock() }
        return chronologicalLocked()
    }

    /// 指定插件的事件（时间顺序）。
    public func events(for pluginID: PluginID) -> [DiagnosticTimelineEvent] {
        allEvents().filter { $0.pluginID == pluginID }
    }

    /// 指定插件与代次的事件（时间顺序）。
    public func events(
        for pluginID: PluginID, generation: GenerationID
    ) -> [DiagnosticTimelineEvent] {
        allEvents().filter { $0.pluginID == pluginID && $0.generation == generation }
    }

    /// 最近 `limit` 条事件（时间顺序；limit ≤ 0 返回空）。
    public func recentEvents(limit: Int) -> [DiagnosticTimelineEvent] {
        guard limit > 0 else { return [] }
        let all = allEvents()
        return Array(all.suffix(limit))
    }

    /// 仍有驻留事件的插件 ID（按原始 ID 排序，去重）。
    public func pluginIDsWithEvents() -> [PluginID] {
        var seen = Set<String>()
        var result: [PluginID] = []
        for event in allEvents() where seen.insert(event.pluginID.rawValue).inserted {
            result.append(event.pluginID)
        }
        return result.sorted { $0.rawValue < $1.rawValue }
    }

    // MARK: - 内部实现

    private func allocateSequenceLocked() -> Int64 {
        defer { nextSequence += 1 }
        return nextSequence
    }

    private func appendLocked(_ event: DiagnosticTimelineEvent) {
        storage[writeIndex] = event
        writeIndex = (writeIndex + 1) % capacity
        if storedCount < capacity { storedCount += 1 }
    }

    /// 持锁调用：按写入环顺序展开为时间顺序。
    private func chronologicalLocked() -> [DiagnosticTimelineEvent] {
        guard storedCount > 0 else { return [] }
        if storedCount < capacity {
            return (0..<storedCount).compactMap { storage[$0] }
        }
        // 已写满：最旧事件位于 writeIndex，向后环绕展开即时间顺序。
        var result: [DiagnosticTimelineEvent] = []
        result.reserveCapacity(capacity)
        for offset in 0..<capacity {
            if let event = storage[(writeIndex + offset) % capacity] {
                result.append(event)
            }
        }
        return result
    }

    private func sanitizedMethodName(_ methodName: String) -> String {
        DiagnosticsRedactor.redactSummary(
            methodName, maximumLength: Self.maximumMethodNameLength
        )
    }

    private func sanitizedErrorKind(_ errorKind: String) -> String {
        DiagnosticsRedactor.redactSummary(
            errorKind, maximumLength: Self.maximumErrorKindLength
        )
    }

    private func sanitizedSummary(_ summary: String) -> String {
        DiagnosticsRedactor.redactSummary(
            summary, maximumLength: Self.maximumSummaryLength
        )
    }
}
