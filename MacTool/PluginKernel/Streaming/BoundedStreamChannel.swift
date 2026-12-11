//
// BoundedStreamChannel.swift
// MacTool 插件平台 · PluginKernel 模块 · Streaming
//
// 有界流式正文通道与慢消费者背压（T22；docs/plugin-implementation-tasks.md
// T22；docs/plugin-sdk-protocol.md 第 5、10 节）：
// - 每流一个通道：严格序号校验（从 1 或预期基线单调递增；重复 seq 与
//   跳号一律拒绝）、单块 32 KiB UTF-8 配额校验（超限拒绝
//   quotaExceeded）；校验与入队在同一临界区完成，保证序号原子性；
// - 有界在途缓冲（容量可配置，默认对齐协议"同流最多一个未确认块"）：
//   消费回调慢（挂起）导致缓冲满时，append 挂起等待背压释放，
//   绝不丢弃任何正文块；
// - 串行交付泵：按入队顺序逐块交付绑定 `CallOptions.bodyConsumer`
//   形态的消费回调；`awaitDelivery` 语义下 append 返回代表该块已
//   交付有界消费者（ack 语义，不是磁盘持久化）；
// - 消费回调抛错：立即中止流，唤醒全部挂起者（抛出原始错误），并经
//   注册表的取消回调级联请求/通知所属 ManagedOperation 取消；
//   最终终态仍由真实结果/期限/断线裁决（取消确认不是终态）；
// - finish(lastSeq:)：等待缓冲全部交付后校验 lastSeq 与实际收到的
//   最后一个序号完全一致，不一致拒绝提交（流转入中止态）；
// - 全部状态由内部互斥锁保护；挂起一律发生在锁外；等待全部由交付/
//   入队/中止路径显式唤醒，绝不使用真实 Task.sleep 或轮询。
//

import Foundation
import PluginSDK

/// 有界流式正文通道：一个流一个实例；串行交付、背压挂起、零丢失。
public final class BoundedStreamChannel: @unchecked Sendable, CustomStringConvertible {
    /// 流标识（宿主分配）。
    public let streamID: StreamID
    /// 所属操作标识。
    public let operationID: OperationID
    /// 在途缓冲容量（≥ 1；默认对齐协议"同流最多一个未确认正文块"）。
    public let capacity: Int

    /// 正文消费回调（`CallOptions.bodyConsumer` 形态）；返回代表接收
    /// 该块，抛错则中止流并请求取消所属操作。
    private let consumer: @Sendable (StreamID, String) async throws -> Void
    /// 中止回调（注册表接线：级联请求/通知所属操作取消）。
    private let onAbort: (@Sendable () -> Void)?
    /// 背压观测回调：生产者因缓冲满而登记挂起时触发（测试与诊断用，
    /// 在锁外调用，绝不阻塞交付路径）。
    private let onProducerBlocked: (@Sendable () -> Void)?

    private struct Chunk {
        let seq: Int64
        let text: String
    }

    /// 终态：open（接受追加）→ closing（收尾中，拒绝新追加）→
    /// completed（完成）/ aborted（中止，含原因）。
    private enum TerminalState {
        case open
        case closing
        case completed
        case aborted(any Error)
    }

    private let lock = NSLock()
    private var terminal: TerminalState = .open
    /// 在途缓冲（严格按序号入队）。
    private var buffer: [Chunk] = []
    /// 最后一个已入队（预占）的序号；期望序号 = 该值 + 1。
    private var lastEnqueuedSeq: Int64 = 0
    /// 最后一个已交付消费者的序号。
    private var deliveredSeq: Int64 = 0
    /// 背压挂起的生产者（FIFO；交付腾出槽位时按序唤醒一个）。
    private var producerWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    /// 等待交付确认的调用者（ack 语义；按序号核销）。
    private var deliveryWaiters: [UUID: (seq: Int64, continuation: CheckedContinuation<Void, Error>)] = [:]
    /// 交付泵在空缓冲时的挂起点（入队/中止/完成时显式唤醒）。
    private var pumpWaiter: CheckedContinuation<Chunk?, Never>?
    /// 交付泵任务（首个成功入队时启动；完成/中止后自然退出）。
    private var pumpTask: Task<Void, Never>?

    /// 公开构造：容量必须 ≥ 1，否则抛 `PluginError`（kind: invalidState）。
    public init(
        streamID: StreamID,
        operationID: OperationID,
        capacity: Int = ProtocolQuotas.maxUnackedStreamChunksPerStream,
        consumer: @escaping @Sendable (StreamID, String) async throws -> Void,
        onAbort: (@Sendable () -> Void)? = nil,
        onProducerBlocked: (@Sendable () -> Void)? = nil
    ) throws {
        guard capacity >= 1 else {
            throw PluginError.invalidState(
                "流缓冲容量必须 ≥ 1（streamID: \(streamID.rawValue)）"
            )
        }
        self.streamID = streamID
        self.operationID = operationID
        self.capacity = capacity
        self.consumer = consumer
        self.onAbort = onAbort
        self.onProducerBlocked = onProducerBlocked
    }

    // MARK: - 追加正文

    /// 内核/SDK events 路径：序号由通道维护（严格从 1 单调递增）。
    /// `awaitDelivery` 为 true 时挂起至该块交付消费者（ack 语义）。
    @discardableResult
    public func append(_ text: String, awaitDelivery: Bool = false) async throws -> Int64 {
        try await enqueue(text: text, declaredSeq: nil, awaitDelivery: awaitDelivery)
    }

    /// 入站 wire 路径（对接 T05 `StreamAppendParams`）：显式 seq 校验，
    /// 重复与跳号一律拒绝；`awaitDelivery` 缺省为 true（确认表示交付）。
    @discardableResult
    public func append(
        _ text: String, seq: Int64, awaitDelivery: Bool = true
    ) async throws -> Int64 {
        try await enqueue(text: text, declaredSeq: seq, awaitDelivery: awaitDelivery)
    }

    // MARK: - 结束与中止

    /// 结束流：等待全部已入队块交付完毕后，校验 `lastSeq` 与实际收到
    /// 的最后一个序号完全一致；不一致拒绝提交（流转入中止态并报告
    /// 缺失）。完成后拒绝继续追加。
    public func finish(lastSeq: Int64) async throws {
        // 阶段 1：标记收尾（拒绝新追加）并取 drain 目标序号。
        let drainTarget = try beginFinish()
        // 阶段 2：等待 drain——全部已入队块交付完毕（deliveredSeq 追平）。
        try await waitForDelivery(of: drainTarget)
        // 阶段 3：核验 lastSeq 并收敛终态。
        try tryCompleteFinish(lastSeq: lastSeq)
    }

    /// 阶段 1（同步；锁调用不出现在异步上下文）：open → closing，
    /// 返回 drain 目标（最后一个已入队序号）。
    private func beginFinish() throws -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        switch terminal {
        case .aborted(let cause):
            throw cause
        case .closing, .completed:
            throw StreamChannelError.streamClosed(
                operationID: operationID, streamID: streamID
            ).pluginError
        case .open:
            terminal = .closing
            return lastEnqueuedSeq
        }
    }

    /// 阶段 3（同步；锁调用不出现在异步上下文）：核验 lastSeq 与
    /// 实际交付的最后序号一致；不一致拒绝提交并转入中止态。
    private func tryCompleteFinish(lastSeq: Int64) throws {
        lock.lock()
        var failure: Error?
        if lastSeq != deliveredSeq {
            failure = StreamChannelError.lastSeqMismatch(
                operationID: operationID, streamID: streamID,
                deliveredLastSeq: deliveredSeq, declaredLastSeq: lastSeq
            ).pluginError
        }
        var producerWoken: [CheckedContinuation<Void, Error>] = []
        var deliveryWoken: [CheckedContinuation<Void, Error>] = []
        if let failure {
            terminal = .aborted(failure)
            buffer.removeAll()
            producerWoken = producerWaiters.map(\.continuation)
            producerWaiters.removeAll()
            deliveryWoken = deliveryWaiters.values.map(\.continuation)
            deliveryWaiters.removeAll()
        } else {
            terminal = .completed
        }
        let pumpWake = pumpWaiter
        pumpWaiter = nil
        lock.unlock()

        if let failure {
            for continuation in producerWoken { continuation.resume(throwing: failure) }
            for continuation in deliveryWoken { continuation.resume(throwing: failure) }
            throw failure
        }
        // 完成：唤醒挂起中的交付泵使其退出（空缓冲 + completed → nil）。
        pumpWake?.resume(returning: nil)
    }

    /// 中止流（消费回调抛错、操作终结或显式取消）：唤醒全部挂起者并
    /// 抛出 `cause`，拒绝后续追加；幂等（已终结的流无副作用）。
    public func abort(cause: any Error) {
        lock.lock()
        var alreadyTerminal = false
        switch terminal {
        case .aborted, .completed: alreadyTerminal = true
        case .open, .closing: alreadyTerminal = false
        }
        if alreadyTerminal {
            lock.unlock()
            return
        }
        terminal = .aborted(cause)
        buffer.removeAll()
        let producerWoken = producerWaiters.map(\.continuation)
        producerWaiters.removeAll()
        let deliveryWoken = deliveryWaiters.values.map(\.continuation)
        deliveryWaiters.removeAll()
        let pumpWake = pumpWaiter
        pumpWaiter = nil
        lock.unlock()

        // Publish operation cancellation before error acknowledgements resume
        // producers; otherwise awaitDelivery can throw before cancellation exists.
        // Keep callbacks outside the lock because cancellation can close this stream.
        onAbort?()
        for continuation in producerWoken { continuation.resume(throwing: cause) }
        for continuation in deliveryWoken { continuation.resume(throwing: cause) }
        pumpWake?.resume(returning: nil)
    }

    // MARK: - 状态快照

    /// 是否仍接受追加（open 状态）。
    public var isAcceptingAppends: Bool {
        lock.lock()
        defer { lock.unlock() }
        if case .open = terminal { return true }
        return false
    }

    /// 最后一个已交付消费者的序号（结果摘要 lastSeq 依据）。
    public var lastDeliveredSeq: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return deliveredSeq
    }

    /// 最后一个已入队的序号（诊断）。
    public var lastEnqueuedSequence: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return lastEnqueuedSeq
    }

    /// 在途缓冲中的块数（诊断）。
    public var pendingBufferCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return buffer.count
    }

    /// 背压挂起中的生产者数量（诊断）。
    public var waitingProducerCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return producerWaiters.count
    }

    public var description: String {
        lock.lock()
        let status: String
        switch terminal {
        case .open: status = "open"
        case .closing: status = "closing"
        case .completed: status = "completed"
        case .aborted: status = "aborted"
        }
        let summary = "BoundedStreamChannel(\(streamID.rawValue)@\(operationID.rawValue), "
            + "cap: \(capacity), buffer: \(buffer.count), "
            + "enqueued: \(lastEnqueuedSeq), delivered: \(deliveredSeq), \(status))"
        lock.unlock()
        return summary
    }

    // MARK: - 内部实现：入队（校验 + 背压 + 入队同一临界区）

    /// 追加正文：单块字节配额先行校验；随后循环尝试"校验 + 入队"——
    /// 缓冲满时登记背压等待者挂起，交付腾出槽位后按 FIFO 唤醒重试；
    /// 序号校验与入队在同一临界区完成，保证重复/跳号判定原子性。
    private func enqueue(
        text: String, declaredSeq: Int64?, awaitDelivery: Bool
    ) async throws -> Int64 {
        let byteCount = text.utf8.count
        guard byteCount <= ProtocolQuotas.maxStreamChunkBytes else {
            throw StreamChannelError.chunkTooLarge(
                operationID: operationID, streamID: streamID, byteCount: byteCount
            ).pluginError
        }
        var assignedSeq: Int64 = 0
        while assignedSeq == 0 {
            let waiterID = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    var enqueued = false
                    var resumeError: Error?
                    var pumpWake: CheckedContinuation<Chunk?, Never>?
                    var blocked = false
                    lock.lock()
                    switch terminal {
                    case .aborted(let cause):
                        resumeError = cause
                    case .closing, .completed:
                        resumeError = StreamChannelError.streamClosed(
                            operationID: operationID, streamID: streamID
                        ).pluginError
                    case .open:
                        if buffer.count >= capacity {
                            // 背压：登记后挂起，交付腾出槽位时按 FIFO 唤醒。
                            producerWaiters.append((id: waiterID, continuation: continuation))
                            blocked = true
                        } else {
                            do {
                                let seq = try validateAndEnqueueLocked(
                                    text: text, declaredSeq: declaredSeq
                                )
                                assignedSeq = seq
                                enqueued = true
                                startPumpIfNeededLocked()
                                pumpWake = takePumpWakeLocked()
                            } catch {
                                resumeError = error
                            }
                        }
                    }
                    lock.unlock()
                    if enqueued {
                        continuation.resume()
                    } else if let resumeError {
                        continuation.resume(throwing: resumeError)
                    }
                    pumpWake?.resume(returning: nil)
                    if blocked { onProducerBlocked?() }
                }
            } onCancel: { [weak self] in
                self?.cancelProducerWaiter(id: waiterID)
            }
        }
        if awaitDelivery {
            // ack 语义：挂起至该块交付有界消费者（不是磁盘持久化）。
            try await waitForDelivery(of: assignedSeq)
        }
        return assignedSeq
    }

    /// 序号校验并入队（调用方持锁）：declaredSeq 必须等于期望序号
    /// （lastEnqueuedSeq + 1）；重复（小于）与跳号（大于）一律拒绝；
    /// 成功则入队并推进期望序号。
    private func validateAndEnqueueLocked(
        text: String, declaredSeq: Int64?
    ) throws -> Int64 {
        let expectedSeq = lastEnqueuedSeq + 1
        let seq: Int64
        if let declaredSeq {
            if declaredSeq < expectedSeq {
                throw StreamChannelError.duplicateSequence(
                    operationID: operationID, streamID: streamID, seq: declaredSeq
                ).pluginError
            }
            if declaredSeq > expectedSeq {
                throw StreamChannelError.skippedSequence(
                    operationID: operationID, streamID: streamID,
                    expectedSeq: expectedSeq, actualSeq: declaredSeq
                ).pluginError
            }
            seq = declaredSeq
        } else {
            seq = expectedSeq
        }
        buffer.append(Chunk(seq: seq, text: text))
        lastEnqueuedSeq = seq
        return seq
    }

    // MARK: - 内部实现：交付泵

    /// 启动交付泵（首个成功入队时调用；调用方持锁）。
    private func startPumpIfNeededLocked() {
        guard pumpTask == nil else { return }
        pumpTask = Task { await self.pumpLoop() }
    }

    /// 泵循环：按入队顺序逐块交付消费回调；消费回调抛错立即中止流。
    private func pumpLoop() async {
        while true {
            guard let chunk = await nextChunkForDelivery() else { return }
            do {
                try await consumer(streamID, chunk.text)
                markDelivered(seq: chunk.seq)
            } catch {
                abort(cause: error)
                return
            }
        }
    }

    /// 取下一块（空缓冲且未终结时挂起；入队/中止/完成路径显式唤醒）。
    /// 入队与终态唤醒同为 nil：仅空缓冲且终态才退出，入队唤醒后
    /// 循环重查取块，避免泵误退出后新块永不交付。
    private func nextChunkForDelivery() async -> Chunk? {
        while true {
            let chunk: Chunk? = await withCheckedContinuation { (continuation: CheckedContinuation<Chunk?, Never>) in
                lock.lock()
                if !buffer.isEmpty {
                    let chunk = buffer.removeFirst()
                    let woken = takeProducerWaitersLocked(1)
                    lock.unlock()
                    for waiter in woken { waiter.resume() }
                    continuation.resume(returning: chunk)
                    return
                }
                switch terminal {
                case .aborted, .completed:
                    lock.unlock()
                    continuation.resume(returning: nil)
                case .open, .closing:
                    pumpWaiter = continuation
                    lock.unlock()
                }
            }
            if let chunk { return chunk }
            let snapshot: (hasBuffered: Bool, isTerminal: Bool) = lock.withLock {
                let hasBuffered = !buffer.isEmpty
                let isTerminal: Bool
                switch terminal {
                case .aborted, .completed: isTerminal = true
                case .open, .closing: isTerminal = false
                }
                return (hasBuffered, isTerminal)
            }
            if snapshot.isTerminal && !snapshot.hasBuffered { return nil }
        }
    }

    /// 记录交付完成并核销等待该序号的 ack 等待者。
    private func markDelivered(seq: Int64) {
        var toResume: [CheckedContinuation<Void, Error>] = []
        lock.lock()
        if seq > deliveredSeq { deliveredSeq = seq }
        var remaining: [UUID: (seq: Int64, continuation: CheckedContinuation<Void, Error>)] = [:]
        for (id, waiter) in deliveryWaiters {
            if waiter.seq <= deliveredSeq {
                toResume.append(waiter.continuation)
            } else {
                remaining[id] = waiter
            }
        }
        deliveryWaiters = remaining
        lock.unlock()
        for continuation in toResume { continuation.resume() }
    }

    // MARK: - 内部实现：等待者管理

    /// 等待指定序号交付完毕（ack 语义；中止时抛出中止原因）。
    private func waitForDelivery(of seq: Int64) async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                var resumeImmediately = false
                var resumeError: Error?
                lock.lock()
                if deliveredSeq >= seq {
                    resumeImmediately = true
                } else if case .aborted(let cause) = terminal {
                    resumeError = cause
                } else if Task.isCancelled {
                    resumeError = CancellationError()
                } else {
                    deliveryWaiters[waiterID] = (seq: seq, continuation: continuation)
                }
                lock.unlock()
                if resumeImmediately { continuation.resume() }
                if let resumeError { continuation.resume(throwing: resumeError) }
            }
        } onCancel: { [weak self] in
            self?.cancelDeliveryWaiter(id: waiterID)
        }
    }

    /// 取消背压等待者（任务被取消时确定性唤醒，幂等）。
    private func cancelProducerWaiter(id: UUID) {
        var woken: CheckedContinuation<Void, Error>?
        lock.lock()
        if let index = producerWaiters.firstIndex(where: { $0.id == id }) {
            woken = producerWaiters.remove(at: index).continuation
        }
        lock.unlock()
        woken?.resume(throwing: CancellationError())
    }

    /// 取消交付确认等待者（任务被取消时确定性唤醒，幂等）。
    private func cancelDeliveryWaiter(id: UUID) {
        var woken: CheckedContinuation<Void, Error>?
        lock.lock()
        if let waiter = deliveryWaiters.removeValue(forKey: id) {
            woken = waiter.continuation
        }
        lock.unlock()
        woken?.resume(throwing: CancellationError())
    }

    /// 按序取出至多 count 个背压等待者（调用方持锁）。
    private func takeProducerWaitersLocked(
        _ count: Int
    ) -> [CheckedContinuation<Void, Error>] {
        var taken: [CheckedContinuation<Void, Error>] = []
        while taken.count < count, !producerWaiters.isEmpty {
            taken.append(producerWaiters.removeFirst().continuation)
        }
        return taken
    }

    /// 摘走挂起中的交付泵唤醒点（调用方持锁；无则返回 nil）。
    private func takePumpWakeLocked() -> CheckedContinuation<Chunk?, Never>? {
        guard let waiting = pumpWaiter else { return nil }
        pumpWaiter = nil
        return waiting
    }
}
