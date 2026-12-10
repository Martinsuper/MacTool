//
// KernelOperationEvents.swift
// MacTool 插件平台 · PluginKernel 模块 · Streaming
//
// 内核操作事件出口（T22，docs/plugin-implementation-tasks.md T22；
// docs/plugin-sdk-protocol.md 第 4、5、8.1、10 节）：
// - ProgressThrottler：可注入单调时钟下的进度合并节流——窗口内高频
//   进度按"末值合并"，每窗口最多发出一次（默认窗口 = 1000ms /
//   maxProgressPerSecond = 50ms，即每操作 ≤ 20 次每秒）；不阻塞
//   操作、绝不压垮消费端，进度可合并或丢弃旧值；
// - KernelOperationEvents：OperationEvents 的内核实现——progress 走
//   合并节流；append 路由到 StreamRegistry 的流通道（归属核验、
//   序号与配额校验），awaitDelivery 语义：返回代表该块已交付有界
//   消费者（ack 语义，绝不丢弃正文块）。
//

import Foundation
import PluginSDK

// MARK: - 进度合并节流

/// 进度合并节流器：窗口内高频进度按末值合并，每窗口最多发出一次。
/// 状态由内部互斥锁保护；等待由注入时钟的一次性期限回调驱动
/// （测试注入 VirtualClock 适配器，推进完全由 advance 驱动）。
public final class ProgressThrottler: @unchecked Sendable, CustomStringConvertible {
    /// 注入的单调时钟（读数与期限调度）。
    private let clock: any OperationClock
    /// 进度出口（宿主进度通道；实现须快速返回，不承载业务阻塞）。
    private let sink: @Sendable (ProgressEvent) async -> Void
    /// 合并窗口毫秒（默认 50ms = 1000ms / 每秒 20 次上限）。
    private let windowMilliseconds: Int64

    private let lock = NSLock()
    /// 窗口内待合并的进度（末值合并：后被替换，仅保留最新）。
    private var pendingEvent: ProgressEvent?
    /// 上次发出时刻（时钟毫秒）。
    private var lastEmittedMs: Int64?
    /// 窗口到期刷新句柄（一次性）。
    private var flushHandle: (any OperationDeadlineHandle)?

    /// 公开构造：窗口必须 ≥ 1 毫秒。
    public init(
        clock: any OperationClock,
        sink: @escaping @Sendable (ProgressEvent) async -> Void,
        windowMilliseconds: Int64 = Int64(1000 / ProtocolQuotas.maxProgressPerSecond)
    ) throws {
        guard windowMilliseconds >= 1 else {
            throw PluginError.invalidState("进度合并窗口必须 ≥ 1 毫秒")
        }
        self.clock = clock
        self.sink = sink
        self.windowMilliseconds = windowMilliseconds
    }

    /// 提交进度：窗口外立即发出（不阻塞调用方之外的其他工作）；
    /// 窗口内合并为待发末值并登记一次性刷新，绝不丢弃交付责任。
    /// 锁调用经由同步辅助完成（不出现在异步上下文）。
    public func submit(_ event: ProgressEvent) async {
        let decision = decideSubmit(event)
        if let scheduleAtMs = decision.scheduleAtMs {
            let handle = clock.scheduleDeadline(
                deadlineMilliseconds: scheduleAtMs,
                identifier: "progress-window-flush"
            ) { [weak self] in
                self?.flushPending()
            }
            // 竞态保护：登记期间窗口已刷新则撤销新句柄。
            if !storeFlushHandle(handle) {
                handle.cancel()
            }
        }
        if decision.shouldEmit {
            await sink(event)
        }
    }

    private struct SubmitDecision {
        let shouldEmit: Bool
        let scheduleAtMs: Int64?
    }

    /// 决策（同步）：窗口外立即发出并丢弃滞留旧值；窗口内末值合并。
    private func decideSubmit(_ event: ProgressEvent) -> SubmitDecision {
        lock.lock()
        defer { lock.unlock() }
        let nowMs = clock.nowMilliseconds
        if let lastEmittedMs, nowMs < lastEmittedMs + windowMilliseconds {
            // 窗口内：末值合并（旧值被替换）。
            pendingEvent = event
            if flushHandle == nil {
                return SubmitDecision(
                    shouldEmit: false, scheduleAtMs: lastEmittedMs + windowMilliseconds
                )
            }
            return SubmitDecision(shouldEmit: false, scheduleAtMs: nil)
        }
        // 窗口外：立即发出；滞留旧值一并丢弃（进度可合并/丢弃旧值）。
        pendingEvent = nil
        lastEmittedMs = nowMs
        return SubmitDecision(shouldEmit: true, scheduleAtMs: nil)
    }

    /// 登记刷新句柄（同步）；返回 false 表示窗口已并发刷新（应撤销）。
    private func storeFlushHandle(_ handle: any OperationDeadlineHandle) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if flushHandle != nil { return false }
        flushHandle = handle
        return true
    }

    /// 窗口到期：发出合并后的末值（无待发值则空转一次）。
    private func flushPending() {
        lock.lock()
        flushHandle = nil
        guard let event = pendingEvent else {
            lock.unlock()
            return
        }
        pendingEvent = nil
        lastEmittedMs = clock.nowMilliseconds
        lock.unlock()
        Task { await sink(event) }
    }

    public var description: String {
        lock.lock()
        defer { lock.unlock() }
        return "ProgressThrottler(window: \(windowMilliseconds)ms, "
            + "pending: \(pendingEvent != nil), lastEmitted: \(lastEmittedMs.map(String.init) ?? "nil"))"
    }
}

// MARK: - 内核操作事件出口

/// 内核 OperationEvents 实现：进度合并节流 + 流式正文经流注册表
/// 交付（归属核验、序号与 32 KiB 配额校验、背压零丢失）。
public final class KernelOperationEvents: OperationEvents, @unchecked Sendable {
    /// 所属操作标识。
    public let operationID: OperationID
    /// 流注册表（流由宿主分配；append 路由到对应流通道）。
    private let registry: StreamRegistry
    /// 进度合并节流器。
    private let throttler: ProgressThrottler

    /// 公开构造。
    public init(
        operationID: OperationID,
        registry: StreamRegistry,
        clock: any OperationClock,
        progressSink: @escaping @Sendable (ProgressEvent) async -> Void,
        progressWindowMilliseconds: Int64 = Int64(1000 / ProtocolQuotas.maxProgressPerSecond)
    ) throws {
        self.operationID = operationID
        self.registry = registry
        self.throttler = try ProgressThrottler(
            clock: clock,
            sink: progressSink,
            windowMilliseconds: progressWindowMilliseconds
        )
    }

    /// 报告进度：经合并节流（每操作 ≤ 20 次每秒；不阻塞操作）。
    public func progress(_ event: ProgressEvent) async {
        await throttler.submit(event)
    }

    /// 追加流式正文：路由到操作名下的流通道；未分配/越权/已结束/
    /// 超配额/序号非法一律拒绝；返回代表该块已交付有界消费者。
    public func append(_ text: String, to stream: StreamID) async throws {
        try await registry.append(
            text: text,
            seq: nil,
            streamID: stream,
            operationID: operationID,
            awaitDelivery: true
        )
    }
}
