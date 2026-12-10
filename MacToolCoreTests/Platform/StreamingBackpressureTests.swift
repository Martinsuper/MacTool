//
// StreamingBackpressureTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T22 流式通道与背压单元测试（docs/plugin-implementation-tasks.md T22；
// docs/plugin-sdk-protocol.md 第 5、10、13 节）：
// - 慢消费者背压：TaskBarrier 卡住 bodyConsumer，推送超出缓冲容量后
//   生产者按背压挂起；放行后全部块按序完整交付、零丢失；
// - 序号校验：重复 seq 拒绝、跳号 seq 拒绝、单块 > 32 KiB 拒绝
//   （quotaExceeded）、完成时 lastSeq 不匹配拒绝提交；
// - 流授权：未分配流拒绝（invalidState）、跨操作越权拒绝
//   （permissionDenied）、已结束流拒绝追加、重复分配拒绝；
//   外部 stream.append 入站回调（T05 StreamAppendParams）交付后 ack；
// - 进度高频发送经 VirtualClock 合并窗口节流（首事件立即发出，
//   窗口内末值合并，每秒 ≤ 20 次）；
// - bodyConsumer 抛错：立即中止流并级联请求/通知所属操作取消；
// - 背压阻塞正文流期间控制请求（requestCancellation / 并行控制任务）
//   立即可响应、不受饥饿；
// - 时间推进全部由 VirtualClock/TaskBarrier 驱动，严禁真实 Task.sleep
//   与轮询；结尾 ResourceCounter.assertNoLeaks()。
//

import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 测试辅助

/// 正文交付记录：按交付顺序记录文本（锁保护，@Sendable）。
final class StreamChunkLog: @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String] = []

    func record(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        texts.append(text)
    }

    var recordedTexts: [String] {
        lock.lock()
        defer { lock.unlock() }
        return texts
    }
}

/// 首块闸门：正文消费者在首个块处挂起，直到测试放行（确定性慢消费者）。
final class FirstChunkGate: @unchecked Sendable {
    private let barrier: TaskBarrier
    private let lock = NSLock()
    private var used = false

    init(barrier: TaskBarrier) {
        self.barrier = barrier
    }

    /// 首次调用挂起在屏障，等待 release(phase: "gate")；后续直接返回。
    func passThrough() async throws {
        guard claimFirst() else { return }
        barrier.arrive(at: "gate")
        try await barrier.waitForRelease(at: "gate")
    }

    /// 首次占位（同步辅助；锁调用不出现在异步上下文）。
    private func claimFirst() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let isFirst = !used
        used = true
        return isFirst
    }
}

/// 进度记录器：sink 交付的进度事件（actor 隔离）。
actor ProgressRecorder {
    private(set) var events: [ProgressEvent] = []

    func record(_ event: ProgressEvent) {
        events.append(event)
    }

    var count: Int { events.count }

    var last: ProgressEvent? { events.last }
}

final class StreamingBackpressureTests: XCTestCase {
    // MARK: - 夹具

    /// 组装操作协调器与只读操作（虚拟时钟；预算 60 秒）。
    private func makeCoordinator() throws -> (
        VirtualClock, OperationCoordinator, ManagedOperation<JSONValue>, OperationID
    ) {
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let coordinator = OperationCoordinator(clock: VirtualOperationClock(clock: clock))
        let operationID = try OperationID("op-stream")
        let operation: ManagedOperation<JSONValue> = try coordinator.start(
            operationID: operationID,
            pluginID: try PluginID("com.example.stream-tools"),
            generation: try GenerationID("gen-a"),
            sideEffectClass: .readOnly,
            requestedBudgetMilliseconds: 60_000
        )
        return (clock, coordinator, operation, operationID)
    }

    /// 组装 T05 StreamAppendParams（外部 stream.append 入站 DTO）。
    private static func streamAppendParams(
        operationID: OperationID, streamID: StreamID, seq: Int64, text: String
    ) throws -> StreamAppendParams {
        try StreamAppendParams(
            json: .object([
                "context": .object([
                    "sessionID": .string("session-a"),
                    "generation": .string("gen-a"),
                    "operationID": .string(operationID.rawValue),
                    "remainingBudgetMs": .number(.int(30_000))
                ]),
                "streamID": .string(streamID.rawValue),
                "seq": .number(.int(seq)),
                "text": .string(text)
            ]),
            path: .root
        )
    }

    // MARK: - 慢消费者背压：零丢失、保序

    /// TaskBarrier 卡住 bodyConsumer：推送超出缓冲容量（2）后生产者
    /// 按背压挂起；放行后全部块按序完整交付且零丢失。
    func testSlowConsumerBackpressurePreservesAllChunksInOrder() async throws {
        let counter = ResourceCounter()
        let (_, _, operation, operationID) = try makeCoordinator()
        let barrier = TaskBarrier(name: "stream-backpressure")
        let log = StreamChunkLog()
        let gate = FirstChunkGate(barrier: barrier)
        let streamID = try StreamID("stream-1")

        let channel = try BoundedStreamChannel(
            streamID: streamID,
            operationID: operationID,
            capacity: 2,
            consumer: { _, chunk in
                try await gate.passThrough() // 首块挂起，模拟慢消费者
                log.record(chunk)
                barrier.arrive(at: "consumed")
            },
            onProducerBlocked: { barrier.arrive(at: "blocked") }
        )

        // 单生产者顺序推送 6 块。
        counter.acquire(.task, identifier: "producer")
        let producer = Task<Void, Error> {
            defer { counter.release(.task, identifier: "producer") }
            for index in 1...6 {
                try await channel.append("chunk-\(index)")
                barrier.arrive(at: "pushed")
            }
        }

        // 首块卡在消费者内（挂起中）。
        try await barrier.waitForArrivals(1, at: "gate")
        // 推送 1–3 完成（容量 2 吸收 2 块 + 首块在消费者内）；
        // 第 4 次推送进入背压挂起（确定性观测钩子）。
        try await barrier.waitForArrivals(3, at: "pushed")
        try await barrier.waitForArrivals(1, at: "blocked")
        XCTAssertEqual(barrier.arrivalCount(at: "pushed"), 3, "缓冲已满，第 4 块必须被背压挂起")
        XCTAssertEqual(channel.waitingProducerCount, 1, "生产者应挂起在背压等待队列")
        XCTAssertLessThanOrEqual(channel.pendingBufferCount, channel.capacity, "在途缓冲必须有界")

        // 放行慢消费者：全部块按序完整交付，零丢失。
        barrier.release(phase: "gate")
        try await barrier.waitForArrivals(6, at: "consumed")
        try await producer.value
        XCTAssertEqual(
            log.recordedTexts, (1...6).map { "chunk-\($0)" }, "交付必须保序且零丢失"
        )

        // 完成校验：lastSeq 与实际收到的最后序号一致。
        // finish 先 drain 等待交付确认，故交付序号断言须在其后（消费者
        // 记录到达与泵标记交付之间存在调度窗口）。
        try await channel.finish(lastSeq: 6)
        XCTAssertEqual(channel.lastDeliveredSeq, 6)

        operation.cancel(reason: "测试结束")
        assertNoLeaks(counter, "慢消费者背压测试")
    }

    // MARK: - 序号校验与 lastSeq

    /// 重复 seq 拒绝、跳号 seq 拒绝、单块 > 32 KiB 拒绝（quotaExceeded）、
    /// 完成时 lastSeq 不匹配拒绝提交、完成后拒绝追加。
    func testSequenceValidationRejectsDuplicateSkipOversizeAndLastSeqMismatch() async throws {
        let counter = ResourceCounter()
        let operationID = try OperationID("op-stream-seq")
        let streamID = try StreamID("stream-seq")
        let channel = try BoundedStreamChannel(
            streamID: streamID, operationID: operationID,
            capacity: 4, consumer: { _, _ in }
        )

        // 自动序号路径：首块 seq = 1。
        let assigned = try await channel.append("a", awaitDelivery: false)
        XCTAssertEqual(assigned, 1)

        // 重复 seq 拒绝（invalidState）。
        do {
            try await channel.append("a-dup", seq: 1, awaitDelivery: false)
            XCTFail("重复 seq 必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
            XCTAssertTrue(error.message.contains("重复"), "诊断信息应说明重复：\(error.message)")
        }
        // 跳号拒绝（期望 2，声明 4；invalidState）。
        do {
            try await channel.append("skip", seq: 4, awaitDelivery: false)
            XCTFail("跳号 seq 必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
            XCTAssertTrue(error.message.contains("跳号"), "诊断信息应说明跳号：\(error.message)")
        }
        try await channel.append("b", seq: 2, awaitDelivery: false)

        // 单块超配额拒绝（quotaExceeded；序号不被消费）。
        let oversized = String(repeating: "x", count: ProtocolQuotas.maxStreamChunkBytes + 1)
        do {
            try await channel.append(oversized, seq: 3, awaitDelivery: false)
            XCTFail("超过 32 KiB 的单块必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .quotaExceeded)
        }
        // 恰好 32 KiB 合法。
        try await channel.append(
            String(repeating: "y", count: ProtocolQuotas.maxStreamChunkBytes),
            seq: 3, awaitDelivery: false
        )

        // 完成 lastSeq 不匹配拒绝（invalidState；流转入中止态）。
        do {
            try await channel.finish(lastSeq: 5)
            XCTFail("lastSeq 不匹配必须拒绝提交")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
            XCTAssertTrue(error.message.contains("lastSeq"), "诊断信息应说明 lastSeq：\(error.message)")
        }
        XCTAssertFalse(channel.isAcceptingAppends, "校验失败后流应已中止")
        do {
            try await channel.append("late", seq: 4, awaitDelivery: false)
            XCTFail("中止流必须拒绝追加")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }
        XCTAssertEqual(channel.lastDeliveredSeq, 3)

        // 正确 lastSeq：完成成功，之后拒绝追加。
        let completed = try BoundedStreamChannel(
            streamID: streamID, operationID: operationID,
            capacity: 2, consumer: { _, _ in }
        )
        try await completed.append("c", seq: 1, awaitDelivery: true)
        try await completed.append("d", seq: 2, awaitDelivery: true)
        try await completed.finish(lastSeq: 2)
        XCTAssertFalse(completed.isAcceptingAppends)
        do {
            try await completed.append("late", seq: 3)
            XCTFail("已完成流必须拒绝追加")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }
        assertNoLeaks(counter, "序号校验测试")
    }

    // MARK: - 流授权与入站 ack

    /// 未分配流拒绝（invalidState）、跨操作越权拒绝（permissionDenied）、
    /// 重复分配拒绝、已结束流拒绝；handleStreamAppend 交付后 ack。
    func testStreamAuthorizationAndWireAppendAck() async throws {
        let counter = ResourceCounter()
        let registry = StreamRegistry()
        let ownerOp = try OperationID("op-owner")
        let otherOp = try OperationID("op-other")
        let streamID = try StreamID("stream-1")
        try registry.allocate(
            streamID: streamID, operationID: ownerOp, capacity: 4,
            consumer: { _, _ in }
        )

        // 未分配流拒绝。
        do {
            try await registry.append(
                text: "x", seq: 1, streamID: try StreamID("stream-9"),
                operationID: ownerOp, awaitDelivery: false
            )
            XCTFail("未分配流必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
            XCTAssertTrue(error.message.contains("未由宿主分配"), "\(error.message)")
        }
        // 跨操作越权拒绝。
        do {
            try await registry.append(
                text: "x", seq: 1, streamID: streamID,
                operationID: otherOp, awaitDelivery: false
            )
            XCTFail("跨操作越权必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .permissionDenied)
        }
        // 重复分配拒绝。
        do {
            try registry.allocate(
                streamID: streamID, operationID: ownerOp, consumer: { _, _ in }
            )
            XCTFail("重复分配必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }

        // 外部 stream.append 入站回调：交付后返回 ack（ackSeq = seq）。
        let ack = try await registry.handleStreamAppend(try Self.streamAppendParams(
            operationID: ownerOp, streamID: streamID, seq: 1, text: "wire-1"
        ))
        XCTAssertEqual(ack.operationID, ownerOp)
        XCTAssertEqual(ack.streamID, streamID)
        XCTAssertEqual(ack.ackSeq, 1)
        _ = try await registry.handleStreamAppend(try Self.streamAppendParams(
            operationID: ownerOp, streamID: streamID, seq: 2, text: "wire-2"
        ))
        XCTAssertEqual(registry.lastDeliveredSeq(streamID: streamID, operationID: ownerOp), 2)
        XCTAssertEqual(
            registry.deliverySummaries(operationID: ownerOp).map(\.lastSeq), [2],
            "结果摘要应列出每个流的 lastSeq"
        )

        // 已结束流拒绝继续追加（invalidState）。
        try await registry.finish(streamID: streamID, operationID: ownerOp, lastSeq: 2)
        do {
            _ = try await registry.handleStreamAppend(try Self.streamAppendParams(
                operationID: ownerOp, streamID: streamID, seq: 3, text: "wire-3"
            ))
            XCTFail("已结束流必须拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
            XCTAssertTrue(error.message.contains("已结束"), "\(error.message)")
        }

        registry.close(operationID: ownerOp)
        XCTAssertEqual(registry.streamCount(operationID: ownerOp), 0)
        assertNoLeaks(counter, "流授权测试")
    }

    // MARK: - 进度合并窗口节流

    /// 高频进度经 VirtualClock 合并窗口节流：首事件立即发出，窗口内
    /// 末值合并，1000ms 内总发出次数 ≤ 21（每秒 ≤ 20 次 + 首事件）。
    func testProgressHighFrequencyMergedByVirtualClockWindow() async throws {
        let counter = ResourceCounter()
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let recorder = ProgressRecorder()
        let registry = StreamRegistry()
        let events = try KernelOperationEvents(
            operationID: try OperationID("op-progress"),
            registry: registry,
            clock: VirtualOperationClock(clock: clock),
            progressSink: { event in await recorder.record(event) }
        )

        // 首个进度立即发出（t=0）。
        await events.progress(try ProgressEvent(fraction: 0.0, message: "p0"))
        // 窗口内高频进度（每 10ms 一次）：末值合并。
        for index in 1...4 {
            await events.progress(
                try ProgressEvent(fraction: Double(index) / 10, message: "p\(index)")
            )
            clock.advance(byMilliseconds: 10)
        }
        // 窗口（t=50）未到期：合并进度尚未发出。
        let beforeWindowFlush = await recorder.count
        XCTAssertEqual(beforeWindowFlush, 1, "窗口到期前不得发出合并进度")
        // 第 5 次高频进度进入同一窗口；推进至窗口到期（t=50）触发刷新。
        await events.progress(try ProgressEvent(fraction: 0.5, message: "p5"))
        clock.advance(byMilliseconds: 10)
        // 合并窗口刷新任务为轻量 Task：让出调度直至其完成（不真实睡眠）。
        for _ in 0..<50 { await Task.yield() }
        let afterWindowFlush = await recorder.count
        XCTAssertEqual(afterWindowFlush, 2, "窗口到期应恰好发出一次合并末值")
        let merged = await recorder.last
        XCTAssertEqual(merged?.message, "p5", "窗口内高频进度应按末值合并")
        XCTAssertEqual(merged?.fraction ?? -1, 0.5, accuracy: 0.0001)

        // 继续高频推进到 1000ms：总发出次数受 20 次每秒上限约束。
        for index in 6...99 {
            await events.progress(
                try ProgressEvent(fraction: Double(index) / 100, message: "p\(index)")
            )
            clock.advance(byMilliseconds: 10)
        }
        // 推进至最后一个合并窗口末尾（t=1000），触发末值 p99 刷新。
        clock.advance(byMilliseconds: 10)
        for _ in 0..<50 { await Task.yield() }
        let total = await recorder.count
        XCTAssertLessThanOrEqual(total, 21, "每操作进度发出不得超过 20 次每秒（含首事件）")
        XCTAssertGreaterThan(total, 2, "进度合并不得吞掉全部事件")
        let last = await recorder.last
        XCTAssertEqual(last?.message, "p99", "末值合并应保留窗口内最新进度")
        assertNoLeaks(counter, "进度合并测试")
    }

    // MARK: - 消费回调失败：中止流并级联取消

    /// bodyConsumer 抛错：立即中止流（append 传播原始错误）并级联
    /// 请求/通知所属 ManagedOperation 取消；后续追加拒绝。
    func testConsumerFailureAbortsStreamAndRequestsOperationCancellation() async throws {
        let counter = ResourceCounter()
        let (_, coordinator, operation, operationID) = try makeCoordinator()
        let registry = StreamRegistry(cancellationDispatcher: { id, reason in
            _ = coordinator.requestCancellation(operationID: id, reason: reason)
        })
        let streamID = try StreamID("stream-1")
        try registry.allocate(
            streamID: streamID, operationID: operationID, capacity: 2,
            consumer: { _, _ in throw PluginError.businessFailure("正文消费者失败") }
        )
        XCTAssertFalse(operation.isCancellationRequested)

        // 消费回调抛错 → append 携带原始错误失败 + 级联请求取消所属操作。
        do {
            try await registry.append(
                text: "x", seq: 1, streamID: streamID,
                operationID: operationID, awaitDelivery: true
            )
            XCTFail("消费回调失败必须传播错误")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .businessFailure)
        }
        XCTAssertTrue(
            operation.isCancellationRequested,
            "消费回调失败必须级联请求取消所属操作"
        )

        // 流已中止：后续追加拒绝（重抛中止原因）。
        do {
            try await registry.append(
                text: "y", seq: 2, streamID: streamID,
                operationID: operationID, awaitDelivery: true
            )
            XCTFail("中止流必须拒绝追加")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .businessFailure)
        }
        XCTAssertEqual(registry.lastDeliveredSeq(streamID: streamID, operationID: operationID), 0)

        // 收敛：操作终结时关闭全部流。
        registry.close(operationID: operationID)
        XCTAssertEqual(registry.streamCount(operationID: operationID), 0)
        operation.cancel(reason: "测试结束")
        assertNoLeaks(counter, "消费者失败测试")
    }

    // MARK: - 背压期间控制请求不饥饿

    /// 正文流被慢消费者阻塞（生产者背压挂起）期间，控制请求
    /// （requestCancellation / 并行控制任务）立即可响应、不受饥饿；
    /// 放行后全部块按序完整交付、零丢失。
    func testControlRequestRemainsResponsiveDuringBodyBackpressure() async throws {
        let counter = ResourceCounter()
        let (_, coordinator, operation, operationID) = try makeCoordinator()
        let registry = StreamRegistry(cancellationDispatcher: { id, reason in
            _ = coordinator.requestCancellation(operationID: id, reason: reason)
        })
        let barrier = TaskBarrier(name: "stream-control")
        let log = StreamChunkLog()
        let gate = FirstChunkGate(barrier: barrier)
        let streamID = try StreamID("stream-1")

        let channel = try BoundedStreamChannel(
            streamID: streamID,
            operationID: operationID,
            capacity: 1,
            consumer: { _, chunk in
                try await gate.passThrough()
                log.record(chunk)
                barrier.arrive(at: "consumed")
            },
            onProducerBlocked: { barrier.arrive(at: "blocked") }
        )

        counter.acquire(.task, identifier: "producer")
        let producer = Task<Void, Error> {
            defer { counter.release(.task, identifier: "producer") }
            // chunk1：入队后被交付泵取走、卡在慢消费者内（缓冲清空）。
            try await channel.append("chunk-1")
            barrier.arrive(at: "pushed")
            // 分段推进：等待测试确认 chunk1 已进入消费者 gate
            // （缓冲已空），消除"泵尚未取走 chunk1"的调度竞态。
            try await barrier.waitForRelease(at: "staged")
            // chunk2：占满容量 1 缓冲；chunk3：背压挂起。
            try await channel.append("chunk-2")
            barrier.arrive(at: "pushed")
            try await channel.append("chunk-3")
            barrier.arrive(at: "pushed")
        }

        // chunk1 卡在消费者内（泵已取走，缓冲为 0）。
        try await barrier.waitForArrivals(1, at: "gate")
        // 放行后续推送：chunk2 占满缓冲、chunk3 背压挂起。
        barrier.release(phase: "staged")
        try await barrier.waitForArrivals(2, at: "pushed")
        try await barrier.waitForArrivals(1, at: "blocked")
        XCTAssertEqual(barrier.arrivalCount(at: "pushed"), 2)
        XCTAssertEqual(channel.waitingProducerCount, 1)

        // 背压阻塞正文流期间：控制请求立即被处理（不被正文队列饿死）。
        XCTAssertEqual(
            coordinator.requestCancellation(operationID: operationID, reason: "用户取消"),
            .accepted
        )
        XCTAssertTrue(operation.isCancellationRequested)
        // 并行控制任务（模拟 health.ping 等控制通道）同样不被饿死。
        counter.acquire(.task, identifier: "control-probe")
        let controlProbe = Task<Void, Never> {
            defer { counter.release(.task, identifier: "control-probe") }
            let probeAck = coordinator.requestCancellation(
                operationID: operationID, reason: "并行控制探测"
            )
            barrier.arrive(at: "probe-\(probeAck.rawValue)")
        }
        try await barrier.waitForArrivals(1, at: "probe-accepted")

        // 放行慢消费者：全部块按序完整交付、零丢失。
        barrier.release(phase: "gate")
        try await barrier.waitForArrivals(3, at: "consumed")
        try await producer.value
        XCTAssertEqual(log.recordedTexts, ["chunk-1", "chunk-2", "chunk-3"])
        try await channel.finish(lastSeq: 3)

        registry.close(operationID: operationID)
        operation.cancel(reason: "测试结束")
        assertNoLeaks(counter, "背压期间控制响应测试")
        _ = controlProbe
    }
}
