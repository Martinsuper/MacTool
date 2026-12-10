//
// BidirectionalRPCTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T17 双向 RPC 与控制调度测试（docs/plugin-sdk-protocol.md 第 6、9、13 节）：
// - 乱序响应精确匹配 & 请求 RequestID 严格单调唯一绝不复用；
// - 双向并发调用：A→B 业务调用过程中 B 反向回调 A 能力请求并成功返回，
//   再完成 A→B 响应（回调期间 A 的原始请求仍在途）；
// - 控制槽位防饥饿：业务槽位被 TaskBarrier 卡住的慢处理器全部占满后，
//   rpc.cancel 与 health.ping 仍立即受理并返回（屏障未放行即返回），
//   随后被取消的请求以 cancelled（1004）终态、未取消的正常完成；
// - 有界队列：入站业务并发超限结构化配额拒绝（1007 quotaExceeded），
//   出站业务帧队列满以结构化背压拒绝且控制帧仍可入队并优先排水；
//   帧层日志污染可诊断关闭（framingFailure 结构化断线唤醒等待者）；
// - 突发断线（EOF）一次性唤醒全部在途等待者；期限到期由注入的虚拟
//   时钟确定性驱动（deadlineExceeded）；未知/重复请求 ID 响应安全丢弃；
// - 全程零真实 Task.sleep：卡顿用 TaskBarrier、时间用 VirtualClock，
//   并发测试任务用 ResourceCounter 记账并在结尾 assertNoLeaks() 归零。
//

import ExtensionTransport
import Foundation
import PluginSDK
import XCTest

final class BidirectionalRPCTests: XCTestCase {
    // MARK: 辅助

    /// 虚拟时钟 → RPCClock 适配器（测试注入，无真实睡眠）。
    private struct VirtualClockAdapter: RPCClock {
        let clock: VirtualClock

        func nowMilliseconds() -> Int64 {
            clock.currentMilliseconds
        }

        func sleepUntil(deadlineMilliseconds: Int64) async {
            await clock.armSleep(untilMilliseconds: deadlineMilliseconds).wait()
        }
    }

    /// 并发事件记录（顺序断言）。
    private final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []

        func record(_ event: String) {
            lock.withLock { events.append(event) }
        }

        func snapshot() -> [String] {
            lock.withLock { events }
        }
    }

    /// 记账式并发任务：登记 ResourceCounter，完成/失败后核销。
    private func spawn<T: Sendable>(
        _ counter: ResourceCounter,
        identifier: String,
        _ body: @escaping @Sendable () async throws -> T
    ) -> Task<T, Error> {
        counter.acquire(.task, identifier: identifier)
        return Task.detached {
            do {
                let result = try await body()
                counter.release(.task, identifier: identifier)
                return result
            } catch {
                counter.release(.task, identifier: identifier)
                throw error
            }
        }
    }

    /// 手工构造响应帧字节（负例注入用）。
    private func frameData(_ json: String) -> Data {
        (try? ContentLengthFrameWriter.encode(body: json)) ?? Data()
    }

    // MARK: 乱序响应匹配与请求 ID 唯一性

    func testOutOfOrderResponsesMatchPendingAndIDsNeverReuse() async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "echo")
        let pair = InMemoryRPCTransportPair()
        let host = BidirectionalRPCChannel(identifier: "host", transport: pair.local)
        let plugin = BidirectionalRPCChannel(identifier: "plugin", transport: pair.remote)

        await plugin.setRequestHandler("slow.echo") { request in
            try await barrier.arriveAndWait(at: "slow")
            return request.params
        }
        await plugin.setRequestHandler("fast.echo") { request in
            barrier.arrive(at: "fast")
            return request.params
        }
        await host.start()
        await plugin.start()

        // req-1：慢请求先发出，处理器卡在屏障
        let slowTask = spawn(counter, identifier: "slow-call") {
            try await host.sendRequest(
                method: "slow.echo", params: .object(["tag": .string("slow")])
            )
        }
        try await barrier.waitForArrivals(1, at: "slow")

        // req-2：快请求后发出、先返回（乱序）
        let fastTask = spawn(counter, identifier: "fast-call") {
            try await host.sendRequest(
                method: "fast.echo", params: .object(["tag": .string("fast")])
            )
        }
        let fastResponse = try await fastTask.value
        XCTAssertEqual(fastResponse.id.rawValue, "req-2")
        XCTAssertEqual(fastResponse.result?["tag"], .string("fast"))
        // req-1 仍在途等待（精确匹配，不互相污染）
        let pendingAfterFast = await host.pendingRequestCount
        XCTAssertEqual(pendingAfterFast, 1)

        barrier.release(phase: "slow")
        let slowResponse = try await slowTask.value
        XCTAssertEqual(slowResponse.id.rawValue, "req-1")
        XCTAssertEqual(slowResponse.result?["tag"], .string("slow"))

        // 请求 ID：单调生成、严格唯一、绝不复用
        let diagnostics = await host.snapshotDiagnostics
        XCTAssertEqual(diagnostics.sentRequestIDs, ["req-1", "req-2"])
        XCTAssertEqual(Set(diagnostics.sentRequestIDs).count, diagnostics.sentRequestIDs.count)
        let pendingAtEnd = await host.pendingRequestCount
        XCTAssertEqual(pendingAtEnd, 0)

        await host.close()
        await plugin.close()
        assertNoLeaks(counter)
    }

    // MARK: 双向并发回调

    func testBidirectionalConcurrentCallbackSucceeds() async throws {
        let counter = ResourceCounter()
        let log = EventLog()
        let pair = InMemoryRPCTransportPair()
        let host = BidirectionalRPCChannel(identifier: "host", transport: pair.local)
        let plugin = BidirectionalRPCChannel(identifier: "plugin", transport: pair.remote)

        // 宿主能力处理器：反向回调发生时宿主自身请求仍在途
        await host.setRequestHandler("capability.request") { request in
            let pending = await host.pendingRequestCount
            log.record("cap-pending=\(pending)")
            return .object([
                "output": .string("cap-ok"),
                "requested": request.params["capabilityID"] ?? .null
            ])
        }
        // 插件命令处理器：执行中反向调用宿主能力并合并结果
        await plugin.setRequestHandler("command.execute") { request in
            let capability = try await plugin.call(
                method: "capability.request",
                params: .object(["capabilityID": .string("clipboard.read")])
            )
            log.record("cap-done")
            guard case .object(var merged) = request.params else {
                return .object([:])
            }
            merged["capEcho"] = capability["output"] ?? .null
            return .object(merged)
        }
        await host.start()
        await plugin.start()

        let original = try await host.call(
            method: "command.execute", params: .object(["commandID": .string("copy")])
        )
        XCTAssertEqual(original["capEcho"], .string("cap-ok"))
        // 顺序：反向回调受理（原请求仍在途）→ 反向调用完成 → 原请求完成
        XCTAssertEqual(log.snapshot(), ["cap-pending=1", "cap-done"])
        let pendingAtEnd = await host.pendingRequestCount
        XCTAssertEqual(pendingAtEnd, 0)

        await host.close()
        await plugin.close()
        assertNoLeaks(counter)
    }

    // MARK: 控制槽位防饥饿

    func testControlSlotsSurviveStuckBusinessHandlers() async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "biz")
        let pair = InMemoryRPCTransportPair()
        let host = BidirectionalRPCChannel(identifier: "host", transport: pair.local)
        let plugin = BidirectionalRPCChannel(
            identifier: "plugin", transport: pair.remote,
            limits: try RPCLimits(maxConcurrentBusinessHandlers: 2)
        )

        await plugin.setRequestHandler("command.stuck") { request in
            try await barrier.arriveAndWait(at: "biz-stuck")
            return .object([
                "done": .bool(true),
                "which": request.params["which"] ?? .null
            ])
        }
        await host.start()
        await plugin.start()

        // 填满全部 2 个业务槽位：先 spawn biz1 并确认其到达屏障（保证
        // req-1 恒为 biz1），再 spawn biz2 并确认两者都卡住（协同线程池
        // 可能先调度 biz2，必须用到达数锚定 ID 归属，消除调度竞态）
        let biz1 = spawn(counter, identifier: "biz-1") {
            try await host.call(
                method: "command.stuck", params: .object(["which": .string("one")])
            )
        }
        try await barrier.waitForArrivals(1, at: "biz-stuck")
        let biz2 = spawn(counter, identifier: "biz-2") {
            try await host.call(
                method: "command.stuck", params: .object(["which": .string("two")])
            )
        }
        try await barrier.waitForArrivals(2, at: "biz-stuck")

        // 控制请求立即受理并返回：取消 req-1 + 健康探测（此时屏障未放行）
        let cancelOutcome = try await host.cancelRequest(
            try RequestID("req-1"), reason: "user-cancelled"
        )
        XCTAssertEqual(cancelOutcome, .cancelled)
        let pong = try await host.call(method: "health.ping", params: .object([:]))
        XCTAssertEqual(pong, .object(["pong": .bool(true)]))
        // 控制返回时业务屏障尚未放行：慢业务没有阻塞控制通道
        XCTAssertFalse(barrier.isReleased(at: "biz-stuck"))

        // 放行：req-2 正常完成；req-1 已被取消 → cancelled（1004）终态
        barrier.release(phase: "biz-stuck")
        let result2 = try await biz2.value
        XCTAssertEqual(result2["done"], .bool(true))
        XCTAssertEqual(result2["which"], .string("two"))
        do {
            _ = try await biz1.value
            XCTFail("req-1 应以 cancelled 终态返回")
        } catch let error as RPCResponseError {
            XCTAssertEqual(error.code, 1004)
            XCTAssertEqual(error.response.error?.errorData?.kind, .cancelled)
        }

        // 请求 ID 严格唯一：req-1..req-4（业务×2 + 取消 + 健康）
        let diagnostics = await host.snapshotDiagnostics
        XCTAssertEqual(diagnostics.sentRequestIDs, ["req-1", "req-2", "req-3", "req-4"])
        XCTAssertEqual(Set(diagnostics.sentRequestIDs).count, diagnostics.sentRequestIDs.count)

        await host.close()
        await plugin.close()
        assertNoLeaks(counter)
    }

    // MARK: 入站配额拒绝 + 帧层污染可诊断关闭

    func testBusinessQuotaRejectionAndFramingPollutionShutdown() async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "quota")
        let pair = InMemoryRPCTransportPair()
        let host = BidirectionalRPCChannel(identifier: "host", transport: pair.local)
        let plugin = BidirectionalRPCChannel(
            identifier: "plugin", transport: pair.remote,
            limits: try RPCLimits(maxConcurrentBusinessHandlers: 1)
        )

        await plugin.setRequestHandler("command.stuck") { _ in
            try await barrier.arriveAndWait(at: "biz-stuck")
            return .object(["done": .bool(true)])
        }
        await host.start()
        await plugin.start()

        // 占满唯一业务槽位
        let biz1 = spawn(counter, identifier: "biz-1") {
            try await host.call(method: "command.stuck", params: .object(["n": .number(.int(1))]))
        }
        try await barrier.waitForArrivals(1, at: "biz-stuck")

        // 第二条业务请求：结构化配额拒绝（1007 quotaExceeded），不无界堆积
        do {
            _ = try await host.call(method: "command.stuck", params: .object(["n": .number(.int(2))]))
            XCTFail("业务并发超限应被结构化拒绝")
        } catch let error as RPCResponseError {
            XCTAssertEqual(error.code, 1007)
            XCTAssertEqual(error.response.error?.errorData?.kind, .quotaExceeded)
        }
        let pluginDiagnostics = await plugin.snapshotDiagnostics
        XCTAssertEqual(pluginDiagnostics.rejectedInboundBusinessCount, 1)

        // 帧层污染：向宿主读侧注入日志污染行 → 帧错误 → 可诊断关闭，
        // 在途等待者以结构化断线错误唤醒（绝不挂死）
        pair.local.deliverRawBytes(Data("plugin wrote a log line\n".utf8))
        do {
            _ = try await biz1.value
            XCTFail("帧污染后 req-1 应以断线错误唤醒")
        } catch let error as RPCChannelError {
            guard case .closed(.framingFailure(let description)) = error else {
                XCTFail("断线原因不符：\(error)")
                return
            }
            XCTAssertTrue(
                description.contains("日志污染"),
                "应携带帧层诊断：\(description)"
            )
        }
        let closedAfterPollution = await host.isClosed
        XCTAssertTrue(closedAfterPollution)
        let reasonAfterPollution = await host.snapshotDiagnostics
        XCTAssertEqual(reasonAfterPollution.closedReason?.isFramingFailure, true)

        // 关闭后的新请求被拒绝
        do {
            _ = try await host.call(
                method: "command.stuck", params: .object(["n": .number(.int(3))])
            )
            XCTFail("关闭后应拒绝新请求")
        } catch let error as RPCChannelError {
            guard case .closed = error else {
                XCTFail("应抛出 closed：\(error)")
                return
            }
        }

        barrier.releaseAll()
        await plugin.close()
        assertNoLeaks(counter)
    }

    // MARK: 突发断线唤醒全部在途等待者

    func testDisconnectWakesAllPendingWaiters() async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "eof")
        let pair = InMemoryRPCTransportPair()
        let host = BidirectionalRPCChannel(identifier: "host", transport: pair.local)
        let plugin = BidirectionalRPCChannel(identifier: "plugin", transport: pair.remote)

        await plugin.setRequestHandler("command.stuck") { _ in
            try await barrier.arriveAndWait(at: "stuck")
            return .object(["done": .bool(true)])
        }
        await host.start()
        await plugin.start()

        var tasks: [Task<JSONValue, Error>] = []
        for index in 0..<4 {
            tasks.append(spawn(counter, identifier: "waiter-\(index)") {
                try await host.call(
                    method: "command.stuck",
                    params: .object(["i": .number(.int(Int64(index)))])
                )
            })
        }
        try await barrier.waitForArrivals(4, at: "stuck")
        let pendingBeforeEOF = await host.pendingRequestCount
        XCTAssertEqual(pendingBeforeEOF, 4)

        // 突发断线：EOF → 全部等待者一次性以结构化断线错误唤醒
        pair.local.deliverEOF()
        for (index, task) in tasks.enumerated() {
            do {
                _ = try await task.value
                XCTFail("等待者 \(index) 应被断线唤醒")
            } catch let error as RPCChannelError {
                XCTAssertEqual(error, .closed(.transportEOF), "等待者 \(index)")
            }
        }
        let closedAfterEOF = await host.isClosed
        XCTAssertTrue(closedAfterEOF)
        let diagnostics = await host.snapshotDiagnostics
        XCTAssertEqual(diagnostics.closedReason, .transportEOF)
        let pendingAfterEOF = await host.pendingRequestCount
        XCTAssertEqual(pendingAfterEOF, 0)

        barrier.releaseAll()
        await plugin.close()
        assertNoLeaks(counter)
    }

    // MARK: 期限到期（虚拟时钟驱动，无真实睡眠）

    func testDeadlineWakesWaiterOnVirtualClock() async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "deadline")
        let clock = VirtualClock(startingAtMilliseconds: 0)
        let pair = InMemoryRPCTransportPair()
        let host = BidirectionalRPCChannel(
            identifier: "host", transport: pair.local,
            clock: VirtualClockAdapter(clock: clock)
        )
        let plugin = BidirectionalRPCChannel(identifier: "plugin", transport: pair.remote)

        await plugin.setRequestHandler("command.never") { _ in
            try await barrier.arriveAndWait(at: "never")
            return .null
        }
        await host.start()
        await plugin.start()

        let call = spawn(counter, identifier: "deadline-call") {
            try await host.call(
                method: "command.never", params: .object([:]),
                timeoutMilliseconds: 5_000
            )
        }
        try await barrier.waitForArrivals(1, at: "never")
        // 期限已在虚拟时钟注册（确定性，无真实睡眠）
        await clock.waitForArmedSleepers(1)
        clock.advance(toMilliseconds: 5_000)

        do {
            _ = try await call.value
            XCTFail("期限到期应唤醒等待者")
        } catch let error as RPCChannelError {
            XCTAssertEqual(error, .deadlineExceeded(method: "command.never"))
        }
        let diagnostics = await host.snapshotDiagnostics
        XCTAssertEqual(diagnostics.deadlineExpiryCount, 1)

        barrier.release(phase: "never")
        await host.close()
        await plugin.close()
        assertNoLeaks(counter)
    }

    // MARK: 未知/重复响应安全丢弃

    func testUnknownAndDuplicateResponsesDroppedSafely() async throws {
        let counter = ResourceCounter()
        let barrier = TaskBarrier(name: "drop")
        let pair = InMemoryRPCTransportPair()
        let host = BidirectionalRPCChannel(identifier: "host", transport: pair.local)
        let plugin = BidirectionalRPCChannel(identifier: "plugin", transport: pair.remote)

        await plugin.setRequestHandler("command.stuck") { _ in
            try await barrier.arriveAndWait(at: "stuck")
            return .null
        }
        await plugin.setRequestHandler("test.ping") { _ in
            .object(["pong": .bool(true)])
        }
        await host.start()
        await plugin.start()

        let call = spawn(counter, identifier: "stuck-call") {
            try await host.sendRequest(method: "command.stuck", params: .object([:]))
        }
        try await barrier.waitForArrivals(1, at: "stuck")

        // 注入：未知 ID 响应 → 正确响应（唤醒等待者）→ 重复响应
        pair.local.deliverRawBytes(frameData(
            #"{"jsonrpc":"2.0","id":"req-999","result":{"x":1}}"#
        ))
        pair.local.deliverRawBytes(frameData(
            #"{"jsonrpc":"2.0","id":"req-1","result":{"echo":true}}"#
        ))
        pair.local.deliverRawBytes(frameData(
            #"{"jsonrpc":"2.0","id":"req-1","result":{"echo":true}}"#
        ))

        let response = try await call.value
        XCTAssertEqual(response.id.rawValue, "req-1")
        XCTAssertEqual(response.result?["echo"], .bool(true))

        // 确定性屏障：第三帧（重复响应）一定先于下一次往返响应被读循环处理
        _ = try await host.call(method: "test.ping", params: .object([:]))
        let diagnostics = await host.snapshotDiagnostics
        XCTAssertEqual(diagnostics.droppedInboundResponseCount, 2)
        let pendingAtEnd = await host.pendingRequestCount
        XCTAssertEqual(pendingAtEnd, 0)

        barrier.releaseAll()
        await host.close()
        await plugin.close()
        assertNoLeaks(counter)
    }

    // MARK: 出站控制优先排水与业务队列背压

    func testOutboundControlPriorityAndBusinessQueueBackpressure() async throws {
        let counter = ResourceCounter()
        let gate = TaskBarrier(name: "write-gate")
        let pair = InMemoryRPCTransportPair()
        let host = BidirectionalRPCChannel(
            identifier: "host", transport: pair.local,
            limits: try RPCLimits(maxQueuedOutboundBusinessFrames: 2)
        )
        // 写端被门闸阻塞：第一帧进入 sink 后卡住
        pair.local.writeGate = {
            try await gate.arriveAndWait(at: "write")
        }
        await host.start()

        try await host.sendNotification(
            method: "notify.biz", params: .object(["i": .number(.int(1))])
        )
        // 确定性：第一帧已在 sink 内被门闸卡住
        try await gate.waitForArrivals(1, at: "write")

        // 业务帧排队至队列上限（sink 内 1 帧 + 队列 2 帧），第 4 帧被结构化背压拒绝
        try await host.sendNotification(
            method: "notify.biz", params: .object(["i": .number(.int(2))])
        )
        try await host.sendNotification(
            method: "notify.biz", params: .object(["i": .number(.int(3))])
        )
        do {
            try await host.sendNotification(
                method: "notify.biz", params: .object(["i": .number(.int(4))])
            )
            XCTFail("业务帧队列应满并拒绝")
        } catch let error as RPCChannelError {
            XCTAssertEqual(error, .quotaExceeded(.outboundBusinessQueueFull(limit: 2)))
        }

        // 业务队列满时控制通知仍可入队（控制车道独立配额，不背业务背压）
        try await host.sendNotification(
            method: "task.progress", params: .object(["p": .number(.int(1))])
        )

        // 放行门闸：控制帧优先于排队的业务帧排水
        gate.release(phase: "write")
        let first = try await pair.remote.read()
        XCTAssertTrue(
            String(decoding: first ?? Data(), as: UTF8.self)
                .contains(#""method":"notify.biz""#)
        )
        let second = try await pair.remote.read()
        XCTAssertTrue(
            String(decoding: second ?? Data(), as: UTF8.self)
                .contains(#""method":"task.progress""#),
            "控制帧应先于排队的业务帧出站"
        )
        let third = try await pair.remote.read()
        XCTAssertTrue(
            String(decoding: third ?? Data(), as: UTF8.self)
                .contains(#""method":"notify.biz""#)
        )
        let fourth = try await pair.remote.read()
        XCTAssertTrue(
            String(decoding: fourth ?? Data(), as: UTF8.self)
                .contains(#""method":"notify.biz""#)
        )

        await host.close()
        assertNoLeaks(counter)
    }

    // MARK: 真实字节流（Pipe）端到端往返

    func testPipeTransportRoundTrip() async throws {
        let counter = ResourceCounter()
        let (hostTransport, pluginTransport) = try PipeFrameTransport.makeCrossedPair()
        let host = BidirectionalRPCChannel(identifier: "host", transport: hostTransport)
        let plugin = BidirectionalRPCChannel(
            identifier: "plugin", transport: pluginTransport
        )

        await plugin.setRequestHandler("test.echo") { request in
            request.params
        }
        await host.start()
        await plugin.start()

        let echo = try await host.call(
            method: "test.echo", params: .object(["ping": .bool(true)])
        )
        XCTAssertEqual(echo, .object(["ping": .bool(true)]))

        await host.close()
        await plugin.close()
        assertNoLeaks(counter)
    }
}

// MARK: - RPCCloseReason 测试辅助

extension RPCCloseReason {
    /// 是否为帧层失败（供断言）。
    var isFramingFailure: Bool {
        if case .framingFailure = self { return true }
        return false
    }
}
