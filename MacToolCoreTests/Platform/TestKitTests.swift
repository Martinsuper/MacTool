//
// TestKitTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T07 TestKit 基础夹具单元测试：
// - 虚拟时钟：推进、确定性唤醒、定时器与取消提前返回（零真实睡眠）；
// - 任务屏障：多阶段确定性推进、取消唤醒与重置；
// - 确定性竞态：等待能力回调期间触发取消；期限截止后迟到回调抵达
//   不污染终态；能力超时与延迟成功均由虚拟时钟驱动；
// - 泄漏检测正反例：正常清理通过 assertNoLeaks；故意遗留任务、订阅、
//   热键、租约或存储时断言必须失败并列出具体残留；
// - 假网络：离线请求记录、目的地校验、响应桩与故障注入；
// - 临时存储：隔离路径、边界检查、清理与泄漏计数联动。
//

import CoreTypes
import Foundation
import PluginSDK
import XCTest

// MARK: - 测试辅助

/// 线程安全事件收集器（同步记录，供定时器回调与并发任务使用）。
final class TestEventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func append(_ entry: String) {
        lock.lock()
        entries.append(entry)
        lock.unlock()
    }

    var snapshot: [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

/// 终态记录器：只允许提交一次终态；后续提交被拒绝并记录为迟到尝试。
actor TerminalRecorder {
    private(set) var committedState: String?
    private(set) var rejectedLateAttempts: [String] = []

    /// 提交终态；首次提交返回 true，后续提交被拒绝并记录。
    @discardableResult
    func commit(_ state: String) -> Bool {
        if committedState == nil {
            committedState = state
            return true
        }
        rejectedLateAttempts.append(state)
        return false
    }

    var state: String? { committedState }
    var lateAttempts: [String] { rejectedLateAttempts }
}

// MARK: - 测试主体

final class TestKitTests: XCTestCase {
    // MARK: 夹具

    /// 组装带假能力客户端的操作上下文。
    private func makeOperationContext(
        capabilities: FakeCapabilityClient,
        resources: (any ResourceAccess)? = nil,
        operationIDRaw: String = "op-testkit"
    ) throws -> StaticOperationContext {
        try OperationContextFixture.makeContext(
            capabilities: capabilities,
            resources: resources ?? TrackedTestResourceAccess(counter: ResourceCounter()),
            operationIDRaw: operationIDRaw
        )
    }

    /// 组装能力定义。
    private func makeCapabilityDefinition(
        rawID: String = "clipboard.write"
    ) throws -> CapabilityDefinition {
        try CapabilityDefinition(
            capabilityID: CapabilityID(rawID),
            purpose: "TestKit 竞态测试",
            effect: .pure
        )
    }

    // MARK: - VirtualClock

    func testVirtualClockAdvanceWakesSleepersInDeadlineOrder() async {
        let clock = VirtualClock()
        let collector = TestEventCollector()

        let first = Task.detached {
            await clock.sleep(milliseconds: 100)
            collector.append("a@\(clock.currentMilliseconds)")
        }
        let second = Task.detached {
            await clock.sleep(milliseconds: 50)
            collector.append("b@\(clock.currentMilliseconds)")
        }
        await clock.waitForArmedSleepers(2)

        // 只推进到 50ms：仅截止期更早的 b 被唤醒。
        await clock.advance(byMilliseconds: 50)
        _ = await second.value
        XCTAssertEqual(clock.sleepingCount, 1)
        XCTAssertEqual(collector.snapshot, ["b@50"])

        // 再推进到 100ms：a 被唤醒。
        await clock.advance(byMilliseconds: 50)
        _ = await first.value
        XCTAssertEqual(clock.currentMilliseconds, 100)
        XCTAssertEqual(collector.snapshot, ["b@50", "a@100"])
        XCTAssertEqual(clock.sleepingCount, 0)
    }

    func testVirtualClockAdvanceToClampsMonotonically() {
        let clock = VirtualClock(startingAtMilliseconds: 10)
        XCTAssertEqual(clock.advance(toMilliseconds: 5), 10)
        XCTAssertEqual(clock.advance(toMilliseconds: 20), 20)
        XCTAssertEqual(clock.advance(byMilliseconds: -5), 20)
        XCTAssertEqual(clock.currentMilliseconds, 20)
    }

    func testVirtualClockTwoPhaseArmSleepIsDeterministic() async {
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "armed")
        let collector = TestEventCollector()

        let waiter = Task.detached {
            let token = clock.armSleep(afterMilliseconds: 100)
            await barrier.arrive(at: "armed")
            await token.wait()
            collector.append("woke-at-\(clock.currentMilliseconds)")
        }
        // 屏障确认“已注册”后再推进：注册竞态被消除。
        try? await barrier.waitForArrivals(1, at: "armed")
        XCTAssertEqual(clock.sleepingCount, 1)
        await clock.advance(byMilliseconds: 100)
        _ = await waiter.value
        XCTAssertEqual(collector.snapshot, ["woke-at-100"])
    }

    func testVirtualClockSleepReturnsEarlyOnTaskCancellation() async {
        let clock = VirtualClock()
        let collector = TestEventCollector()

        let sleeper = Task.detached {
            await clock.sleep(milliseconds: 10_000)
            collector.append("woke")
        }
        await clock.waitForArmedSleepers(1)
        sleeper.cancel()
        _ = await sleeper.value

        XCTAssertEqual(collector.snapshot, ["woke"])
        XCTAssertEqual(clock.sleepingCount, 0)
        XCTAssertEqual(clock.currentMilliseconds, 0)
    }

    func testVirtualClockTimersFireInOrderAndCanBeCancelled() async {
        let clock = VirtualClock()
        let collector = TestEventCollector()

        let cancelled = clock.scheduleTimer(
            afterMilliseconds: 10, identifier: "t10"
        ) { collector.append("t10") }
        _ = clock.scheduleTimer(
            deadlineMilliseconds: 20, identifier: "t20"
        ) { collector.append("t20") }
        _ = clock.scheduleTimer(
            deadlineMilliseconds: 20, identifier: "t20-late"
        ) { collector.append("t20-late") }

        cancelled.cancel()
        XCTAssertTrue(cancelled.isCancelled)
        XCTAssertEqual(clock.scheduledTimerCount, 2)

        await clock.advance(byMilliseconds: 10)
        XCTAssertEqual(collector.snapshot, [])

        await clock.advance(byMilliseconds: 10)
        XCTAssertEqual(collector.snapshot, ["t20", "t20-late"])
        XCTAssertEqual(clock.scheduledTimerCount, 0)
    }

    func testVirtualClockWaitForArmedSleepersWakesOnRegistration() async {
        let clock = VirtualClock()
        let registered = Task.detached {
            await clock.waitForArmedSleepers(1)
            return true
        }
        // 观察者先挂起，注册路径随后主动唤醒它。
        let token = clock.armSleep(afterMilliseconds: 5)
        _ = await registered.value
        token.cancel()
        XCTAssertEqual(clock.sleepingCount, 0)
    }

    // MARK: - TaskBarrier

    func testTaskBarrierDeterministicPhaseProgression() async throws {
        let barrier = TaskBarrier(name: "phases")
        let collector = TestEventCollector()

        func worker(_ name: String) -> Task<Void, Never> {
            Task.detached {
                try? await barrier.arriveAndWait(at: "gate-1")
                collector.append("\(name)-1")
                try? await barrier.arriveAndWait(at: "gate-2")
                collector.append("\(name)-2")
            }
        }
        let a = worker("a")
        let b = worker("b")

        try await barrier.waitForArrivals(2, at: "gate-1")
        // 两个任务都被拦在 gate-1，尚未产生任何阶段输出。
        XCTAssertEqual(collector.snapshot, [])
        barrier.release(phase: "gate-1")

        try await barrier.waitForArrivals(2, at: "gate-2")
        // 到达 gate-2 意味着两个任务的 -1 阶段都已完成。
        XCTAssertEqual(collector.snapshot.filter { $0.hasSuffix("-1") }.sorted(), ["a-1", "b-1"])
        barrier.release(phase: "gate-2")

        _ = await a.value
        _ = await b.value
        XCTAssertEqual(collector.snapshot.sorted(), ["a-1", "a-2", "b-1", "b-2"])
        XCTAssertEqual(barrier.arrivalCount(at: "gate-1"), 2)
        XCTAssertTrue(barrier.isReleased(at: "gate-2"))
    }

    func testTaskBarrierCancellationWakesWaiterDeterministically() async throws {
        let barrier = TaskBarrier()
        let collector = TestEventCollector()

        let waiter = Task.detached {
            do {
                try await barrier.arriveAndWait(at: "gate")
                collector.append("released")
                return "released"
            } catch is CancellationError {
                collector.append("cancelled")
                return "cancelled"
            } catch {
                return "unexpected"
            }
        }
        try await barrier.waitForArrivals(1, at: "gate")
        waiter.cancel()
        let waiterOutcome = await waiter.value
        XCTAssertEqual(waiterOutcome, "cancelled")
        XCTAssertEqual(collector.snapshot, ["cancelled"])

        // reset 后可复用；迟到放行不再唤醒任何等待者。
        barrier.reset()
        XCTAssertEqual(barrier.arrivalCount(at: "gate"), 0)
        barrier.release(phase: "gate")
        XCTAssertEqual(collector.snapshot, ["cancelled"])
    }

    func testTaskBarrierReleasedPhaseAdmitsLateArrivalsImmediately() async throws {
        let barrier = TaskBarrier()
        barrier.release(phase: "gate")
        try await barrier.arriveAndWait(at: "gate")
        XCTAssertEqual(barrier.arrivalCount(at: "gate"), 1)
        try await barrier.waitForArrivals(1, at: "gate")
    }

    // MARK: - 确定性竞态（零 Task.sleep）

    func testCancelWhileWaitingForCapabilityCallbackIsDeterministic() async throws {
        let barrier = TaskBarrier(name: "capability-callback")
        let capability = FakeCapabilityClient()
        let definition = try makeCapabilityDefinition()
        await capability.setStub(
            definition.capabilityID,
            outcome: .suspended(barrier: barrier, phase: "callback")
        )
        let context = try makeOperationContext(capabilities: capability)
        let terminal = TerminalRecorder()

        let operationTask = Task.detached {
            do {
                let value = try await context.capabilities
                    .request(definition: definition, input: .null, operation: context)
                await terminal.commit("succeeded:\(value)")
                return "succeeded"
            } catch is CancellationError {
                await terminal.commit("cancelled")
                return "cancelled"
            } catch {
                await terminal.commit("failed:\(error)")
                return "failed"
            }
        }

        // 任务已真实到达“能力回调挂起点”。
        try await barrier.waitForArrivals(1, at: "callback")
        let records = await capability.calls
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].operationID.rawValue, "op-testkit")

        // 挂起期间触发取消：确定性唤醒，不依赖真实睡眠。
        operationTask.cancel()
        let cancelOutcome = await operationTask.value
        XCTAssertEqual(cancelOutcome, "cancelled")
        let cancelledState = await terminal.state
        XCTAssertEqual(cancelledState, "cancelled")

        // 迟到放行不改变已提交的取消终态，也不产生成功交付。
        barrier.release(phase: "callback")
        let lateState = await terminal.state
        XCTAssertEqual(lateState, "cancelled")
        let finalRecords = await capability.calls
        XCTAssertEqual(finalRecords.count, 1)
    }

    func testLateCallbackAfterDeadlineDoesNotPolluteTerminalState() async throws {
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "late-callback")
        let capability = FakeCapabilityClient()
        let definition = try makeCapabilityDefinition()
        await capability.setStub(
            definition.capabilityID,
            outcome: .suspended(barrier: barrier, phase: "callback")
        )
        let context = try makeOperationContext(capabilities: capability)
        let terminal = TerminalRecorder()

        let operationTask = Task.detached {
            // 能力回调分支：挂起在屏障（模拟晚于期限抵达的回调）。
            let callbackBranch = Task {
                do {
                    let value = try await context.capabilities
                        .request(definition: definition, input: .null, operation: context)
                    await terminal.commit("succeeded:\(value)")
                    return "callback-succeeded"
                } catch {
                    await terminal.commit("cancelled")
                    return "callback-cancelled"
                }
            }
            // 期限分支：两段式注册（屏障确认后再推进，消除注册竞态）。
            let deadlineToken = clock.armSleep(afterMilliseconds: 1_000)
            await barrier.arrive(at: "deadline-armed")
            await deadlineToken.wait()
            await terminal.commit("deadlineExceeded")
            await barrier.arrive(at: "deadline-committed")
            return await callbackBranch.value
        }

        try await barrier.waitForArrivals(1, at: "deadline-armed")
        await clock.advance(byMilliseconds: 1_000)
        try await barrier.waitForArrivals(1, at: "deadline-committed")
        let committedState = await terminal.state
        XCTAssertEqual(committedState, "deadlineExceeded")

        // 期限终态已提交；此刻放行“迟到回调”。
        barrier.release(phase: "callback")
        let callbackOutcome = await operationTask.value
        XCTAssertEqual(callbackOutcome, "callback-succeeded")

        // 迟到的成功被终态记录器拒绝：终态保持 deadlineExceeded。
        let finalState = await terminal.state
        XCTAssertEqual(finalState, "deadlineExceeded")
        let attempts = await terminal.lateAttempts
        XCTAssertEqual(attempts.count, 1)
        XCTAssertTrue(attempts[0].hasPrefix("succeeded"))
        XCTAssertEqual(clock.sleepingCount, 0)
    }

    func testFakeCapabilityTimeoutInjectionIsClockDriven() async throws {
        let clock = VirtualClock()
        let capability = FakeCapabilityClient()
        let definition = try makeCapabilityDefinition()
        await capability.setStub(
            definition.capabilityID,
            outcome: .timeout(clock: clock, afterMilliseconds: 800)
        )
        let context = try makeOperationContext(capabilities: capability)

        let caller = Task.detached {
            do {
                _ = try await context.capabilities
                    .request(definition: definition, input: .null, operation: context)
                return "no-error"
            } catch let error as PluginError {
                return "error:\(error.kind?.rawValue ?? "-")"
            } catch {
                return "unexpected:\(error)"
            }
        }
        await clock.waitForArmedSleepers(1)
        await clock.advance(byMilliseconds: 800)
        let timeoutOutcome = await caller.value
        XCTAssertEqual(timeoutOutcome, "error:deadlineExceeded")
        XCTAssertEqual(clock.currentMilliseconds, 800)
    }

    func testFakeCapabilityDelayedSuccessIsClockDriven() async throws {
        let clock = VirtualClock()
        let capability = FakeCapabilityClient()
        let definition = try makeCapabilityDefinition()
        await capability.setStub(
            definition.capabilityID,
            outcome: .delayedSuccess(
                value: .object(["ok": .bool(true)]),
                clock: clock,
                delayMilliseconds: 250
            )
        )
        let context = try makeOperationContext(capabilities: capability)

        let caller = Task.detached {
            try? await context.capabilities
                .request(definition: definition, input: .null, operation: context)
        }
        await clock.waitForArmedSleepers(1)
        await clock.advance(byMilliseconds: 250)
        let value: JSONValue? = await caller.value
        XCTAssertEqual(value, .object(["ok": .bool(true)]))
    }

    func testFakeCapabilityStubbingAndRecording() async throws {
        let capability = FakeCapabilityClient()
        let allowed = try makeCapabilityDefinition(rawID: "clipboard.write")
        let denied = try makeCapabilityDefinition(rawID: "screen.capture")
        let unknown = try makeCapabilityDefinition(rawID: "window.focus")
        await capability.setStub(allowed.capabilityID, outcome: .success(.object(["ok": .bool(true)])))
        await capability.setStub(denied.capabilityID, outcome: .permissionDenied("未授权录屏"))
        await capability.setDefaultOutcome(
            .failure(PluginError.dependencyUnavailable("内部错误"))
        )
        let context = try makeOperationContext(capabilities: capability)

        let allowedValue = try await capability.request(
            definition: allowed, input: .null, operation: context
        )
        XCTAssertEqual(allowedValue, .object(["ok": .bool(true)]))

        do {
            _ = try await capability.request(definition: denied, input: .null, operation: context)
            XCTFail("权限拒绝应抛错")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .permissionDenied)
            XCTAssertEqual(error.message, "未授权录屏")
        }

        do {
            _ = try await capability.request(definition: unknown, input: .null, operation: context)
            XCTFail("缺省失败应抛错")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .dependencyUnavailable)
        }

        let records = await capability.calls
        XCTAssertEqual(records.count, 3)
        XCTAssertEqual(records.map { $0.sequence }, [1, 2, 3])
        XCTAssertEqual(
            records.map { $0.capabilityID.rawValue },
            ["clipboard.write", "screen.capture", "window.focus"]
        )
        let allowedCallCount = await capability.callCount(for: allowed.capabilityID)
        XCTAssertEqual(allowedCallCount, 1)
    }

    // MARK: - 泄漏检测（正反例）

    func testCleanLifecyclePassesLeakAssertion() async throws {
        let counter = ResourceCounter()
        let scope = TrackedTestScope(counter: counter)
        let lifecycle = TrackedTestLifecycleAccess(
            counter: counter,
            scope: scope,
            permissionStatus: PermissionStatusSnapshot(
                capabilityID: try CapabilityID("clipboard.observe"),
                status: .granted
            )
        )
        let resources = TrackedTestResourceAccess(counter: counter)
        let context = try makeOperationContext(capabilities: FakeCapabilityClient(), resources: resources)

        // 监听 + 热键令牌（绑定作用域，自动记账）。
        let listener = try await lifecycle.subscribe(
            descriptor: LifecycleSubscriptionDescriptor(
                kind: .clipboardChange,
                capabilityID: try CapabilityID("clipboard.observe"),
                purpose: "测试监听"
            )
        )
        let hotkey = try await lifecycle.registerHotkey(
            binding: try DynamicHotkeyBinding(keyCode: 9, modifiers: [.command], purpose: "测试热键")
        )
        XCTAssertEqual(counter.activeCount(.subscription), 1)
        XCTAssertEqual(counter.activeCount(.hotkey), 1)

        // 作用域令牌 + 正常完成的任务。
        try await scope.track(token: try ScopeTrackedToken(lease: try LeaseID("lease-tracked")))
        try await scope.spawn {}

        // 资源租约：创建后立即释放。
        let media = try ResourceMediaMetadata(
            json: .object(["mediaType": .string("text/plain")]), path: .root
        )
        let lease = try await resources.create(
            try ResourceCreateRequest(purpose: "测试资源", media: media, expectedByteLength: 8),
            operation: context
        )
        let released = try await resources.release(
            ResourceReleaseRequest(resourceID: lease.resourceID, leaseID: lease.leaseID),
            operation: context
        )
        XCTAssertTrue(released)

        // 临时存储：写入后清理。
        let storage = try TemporaryPluginStorage(counter: counter)
        try storage.write(Data("hello".utf8), to: "cache/hello.txt")
        storage.cleanup()

        // 全部回收：泄漏断言通过。
        try await lifecycle.release(token: listener)
        try await lifecycle.release(token: hotkey)
        try await scope.releaseTrackedTokens()
        assertNoLeaks(counter, "正常生命周期")
        XCTAssertTrue(counter.inspectLeaks().isEmpty)
        let closes = await scope.closeCount
        XCTAssertEqual(closes, 0)
    }

    func testLeakAssertionDetectsUnreleasedScopeTask() async throws {
        let counter = ResourceCounter()
        let scope = TrackedTestScope(counter: counter)
        let barrier = TaskBarrier(name: "leak-task")

        let hanging = Task.detached {
            try await scope.spawn { try await barrier.arriveAndWait(at: "hang") }
        }
        try await barrier.waitForArrivals(1, at: "hang")
        XCTAssertEqual(counter.activeCount(.task), 1)

        let report = counter.inspectLeaks()
        XCTAssertFalse(report.isEmpty)
        XCTAssertEqual(report.identifiers(for: .task), ["scope-task-1"])
        XCTAssertThrowsError(try counter.assertNoLeaks()) { error in
            guard let leakError = error as? LeakAssertionError else {
                return XCTFail("应为 LeakAssertionError：\(error)")
            }
            XCTAssertTrue(leakError.report.summary.contains("scope-task-1"))
        }

        // 放行并等待任务完成后计数归零（正例回归）。
        barrier.release(phase: "hang")
        _ = try await hanging.value
        try counter.assertNoLeaks()
    }

    func testLeakAssertionDetectsOpenSubscriptionAndHotkey() async throws {
        let counter = ResourceCounter()
        let lifecycle = TrackedTestLifecycleAccess(
            counter: counter,
            permissionStatus: PermissionStatusSnapshot(
                capabilityID: try CapabilityID("clipboard.observe"),
                status: .granted
            )
        )
        _ = try await lifecycle.subscribe(
            descriptor: LifecycleSubscriptionDescriptor(
                kind: .inputTap,
                capabilityID: try CapabilityID("input.observe"),
                purpose: "测试 Tap"
            )
        )
        _ = try await lifecycle.registerHotkey(
            binding: try DynamicHotkeyBinding(keyCode: 15, modifiers: [.option], purpose: "未释放热键")
        )
        XCTAssertEqual(counter.activeCount(.subscription), 1)
        XCTAssertEqual(counter.activeCount(.hotkey), 1)

        let report = counter.inspectLeaks()
        XCTAssertEqual(report.identifiers(for: .subscription), ["listen-1"])
        XCTAssertEqual(report.identifiers(for: .hotkey), ["hotkey-2"])
        XCTAssertThrowsError(try counter.assertNoLeaks()) { error in
            guard let leakError = error as? LeakAssertionError else {
                return XCTFail("应为 LeakAssertionError：\(error)")
            }
            XCTAssertTrue(leakError.report.summary.contains("listen-1"))
            XCTAssertTrue(leakError.report.summary.contains("hotkey-2"))
        }

        // 全部回收后归零。
        await lifecycle.releaseAll()
        try counter.assertNoLeaks()
    }

    func testLeakAssertionDetectsUnreleasedLease() async throws {
        let counter = ResourceCounter()
        let resources = TrackedTestResourceAccess(counter: counter)
        let context = try makeOperationContext(capabilities: FakeCapabilityClient(), resources: resources)
        let media = try ResourceMediaMetadata(
            json: .object(["mediaType": .string("image/png")]), path: .root
        )
        let lease = try await resources.create(
            try ResourceCreateRequest(purpose: "未释放租约", media: media, expectedByteLength: 16),
            operation: context
        )
        XCTAssertEqual(counter.activeCount(.lease), 1)

        let report = counter.inspectLeaks()
        XCTAssertEqual(report.identifiers(for: .lease), [lease.leaseID.rawValue])
        XCTAssertThrowsError(try counter.assertNoLeaks()) { error in
            guard let leakError = error as? LeakAssertionError else {
                return XCTFail("应为 LeakAssertionError：\(error)")
            }
            XCTAssertTrue(leakError.report.summary.contains(lease.leaseID.rawValue))
        }

        // release 后计数归零；重复释放返回 false（幂等核销）。
        let firstRelease = try await resources.release(
            ResourceReleaseRequest(resourceID: lease.resourceID, leaseID: lease.leaseID),
            operation: context
        )
        XCTAssertTrue(firstRelease)
        let secondRelease = try await resources.release(
            ResourceReleaseRequest(resourceID: lease.resourceID, leaseID: lease.leaseID),
            operation: context
        )
        XCTAssertFalse(secondRelease)
        try counter.assertNoLeaks()
    }

    func testLeakAssertionDetectsUncleanedStorage() async throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        try storage.write(Data("data".utf8), to: "blob.txt")
        XCTAssertEqual(counter.activeCount(.storage), 1)

        let report = counter.inspectLeaks()
        XCTAssertEqual(report.identifiers(for: .storage), [storage.identifier])
        XCTAssertThrowsError(try counter.assertNoLeaks()) { error in
            guard let leakError = error as? LeakAssertionError else {
                return XCTFail("应为 LeakAssertionError：\(error)")
            }
            XCTAssertTrue(leakError.report.summary.contains(storage.identifier))
        }

        storage.cleanup()
        try counter.assertNoLeaks()
    }

    func testResourceCounterAcquireReleaseSemantics() {
        let counter = ResourceCounter()
        counter.acquire(.lease, identifier: "lease-1")
        counter.acquire(.lease, identifier: "lease-1")
        counter.acquire(.task, identifier: "task-1")
        XCTAssertEqual(counter.activeCount(.lease), 1)
        XCTAssertEqual(counter.totalActiveCount, 2)

        XCTAssertFalse(counter.release(.lease, identifier: "lease-unknown"))
        XCTAssertTrue(counter.release(.lease, identifier: "lease-1"))
        XCTAssertFalse(counter.release(.lease, identifier: "lease-1"))
        XCTAssertEqual(counter.totalActiveCount, 1)
        counter.reset()
        XCTAssertEqual(counter.totalActiveCount, 0)
        do {
            try counter.assertNoLeaks()
        } catch {
            XCTFail("清空后不应有泄漏：\(error)")
        }
    }

    // MARK: - FakeNetworkBackend

    func testFakeNetworkRecordsRequestsAndRejectsUndeclaredDestinations() async throws {
        let backend = FakeNetworkBackend(allowedDestinations: ["api.example.com"])

        // 未声明目的地被拒绝（请求仍被记录）。
        do {
            _ = try await backend.send(
                FakeNetworkRequest(
                    url: "https://evil.example.net/upload",
                    method: "POST",
                    body: Data("x".utf8)
                )
            )
            XCTFail("未声明目的地应被拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .permissionDenied)
        }

        await backend.setResponse(
            FakeNetworkResponse(statusCode: 200, body: Data("ok".utf8)),
            forDestination: "api.example.com"
        )
        let response = try await backend.send(
            FakeNetworkRequest(
                url: "https://api.example.com/v1/upload",
                method: "POST",
                headers: ["Content-Type": "image/png"],
                body: Data("payload".utf8)
            )
        )
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.body, Data("ok".utf8))

        let records = await backend.recordedRequests
        XCTAssertEqual(records.count, 2)
        let last = records[1]
        XCTAssertEqual(last.url, "https://api.example.com/v1/upload")
        XCTAssertEqual(last.method, "POST")
        XCTAssertEqual(last.headers["Content-Type"], "image/png")
        XCTAssertEqual(last.bodyByteCount, 7)
        XCTAssertEqual(last.bodyDigest, TestKitDigest.sha256Hex(Data("payload".utf8)))
    }

    func testFakeNetworkFaultInjectionIsClockDriven() async throws {
        let clock = VirtualClock()
        let backend = FakeNetworkBackend(clock: clock, allowedDestinations: ["api.example.com"])
        await backend.setFault(.timeout(milliseconds: 1_500), forDestination: "api.example.com")

        let caller = Task.detached {
            do {
                _ = try await backend.send(
                    FakeNetworkRequest(url: "https://api.example.com/v1/data")
                )
                return "no-error"
            } catch let error as PluginError {
                return "error:\(error.kind?.rawValue ?? "-")"
            } catch {
                return "unexpected:\(error)"
            }
        }
        await clock.waitForArmedSleepers(1)
        await clock.advance(byMilliseconds: 1_500)
        let timeoutOutcome = await caller.value
        XCTAssertEqual(timeoutOutcome, "error:deadlineExceeded")
        XCTAssertEqual(clock.currentMilliseconds, 1_500)

        // 断流：副作用结果不明（outcomeUnknown）。
        await backend.setFault(.disconnected, forDestination: "api.example.com")
        do {
            _ = try await backend.send(
                FakeNetworkRequest(url: "https://api.example.com/v1/data", method: "POST")
            )
            XCTFail("断流应抛错")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .outcomeUnknown)
            XCTAssertTrue(error.isOutcomeUnknown)
        }

        // 任意错误注入。
        await backend.setFault(
            .error(PluginError.businessFailure("服务降级")), forDestination: "api.example.com"
        )
        do {
            _ = try await backend.send(
                FakeNetworkRequest(url: "https://api.example.com/v1/data")
            )
            XCTFail("注入错误应抛错")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .businessFailure)
        }
        let records = await backend.recordedRequests
        XCTAssertEqual(records.count, 3)
    }

    func testFakeNetworkDefaultResponseAndHostPrefixMatching() async throws {
        let backend = FakeNetworkBackend(allowedDestinations: ["cdn.example.com", "api.example.com"])
        await backend.setDefaultResponse(FakeNetworkResponse(statusCode: 204))

        let first = try await backend.send(
            FakeNetworkRequest(url: "https://cdn.example.com/assets/a.png")
        )
        let second = try await backend.send(
            FakeNetworkRequest(url: "https://api.example.com/v2/sync")
        )
        XCTAssertEqual(first.statusCode, 204)
        XCTAssertEqual(second.statusCode, 204)

        // 未声明目的地（host 前缀不匹配）仍被拒绝。
        do {
            _ = try await backend.send(
                FakeNetworkRequest(url: "https://evil-api.example.com/v1")
            )
            XCTFail("未声明目的地应被拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .permissionDenied)
        }
    }

    // MARK: - TemporaryPluginStorage

    func testTemporaryPluginStorageIsolationAndBoundary() throws {
        let counter = ResourceCounter()
        let storageA = try TemporaryPluginStorage(counter: counter)
        let storageB = try TemporaryPluginStorage(counter: counter)

        // 隔离：UUID 子目录，且位于系统临时目录命名空间内。
        XCTAssertNotEqual(storageA.rootDirectoryURL, storageB.rootDirectoryURL)
        XCTAssertTrue(
            storageA.rootDirectoryURL.path.hasPrefix(
                FileManager.default.temporaryDirectory.path
            )
        )
        XCTAssertTrue(storageA.rootDirectoryURL.path.contains(TemporaryPluginStorage.rootNamespace))
        XCTAssertEqual(counter.activeCount(.storage), 2)

        // 读写与中间目录创建。
        try storageA.write(Data("hello".utf8), to: "cache/nested/hello.txt")
        XCTAssertEqual(try storageA.read(from: "cache/nested/hello.txt"), Data("hello".utf8))
        XCTAssertTrue(try storageA.fileExists(at: "cache/nested/hello.txt"))

        // 存储间隔离：B 看不到 A 的文件。
        XCTAssertFalse(try storageB.fileExists(at: "cache/nested/hello.txt"))

        // 路径边界检查。
        XCTAssertThrowsError(try storageA.resolvedURL(for: "../escape.txt"))
        XCTAssertThrowsError(try storageA.resolvedURL(for: "/absolute.txt"))
        XCTAssertThrowsError(try storageA.resolvedURL(for: "a/../../escape"))
        XCTAssertThrowsError(try storageA.resolvedURL(for: "./x"))
        XCTAssertThrowsError(try storageA.resolvedURL(for: ""))
        XCTAssertThrowsError(try storageA.write(Data(), to: "../escape.txt"))
        let escapedURL = storageA.rootDirectoryURL.deletingLastPathComponent()
            .appendingPathComponent("escape.txt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: escapedURL.path))

        // 清理：幂等 + 计数核销 + 目录删除。
        storageA.cleanup()
        XCTAssertTrue(storageA.isCleanedUp)
        XCTAssertEqual(counter.activeCount(.storage), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: storageA.rootDirectoryURL.path))
        storageA.cleanup()
        XCTAssertEqual(counter.activeCount(.storage), 1)

        storageB.cleanup()
        assertNoLeaks(counter, "临时存储全部清理")
    }

    func testTemporaryPluginStorageRejectsUnsafeIdentifier() throws {
        let counter = ResourceCounter()
        XCTAssertThrowsError(try TemporaryPluginStorage(counter: counter, identifier: "../evil"))
        XCTAssertThrowsError(try TemporaryPluginStorage(counter: counter, identifier: "a/b"))
        XCTAssertThrowsError(try TemporaryPluginStorage(counter: counter, identifier: ""))
        XCTAssertEqual(counter.activeCount(.storage), 0)
    }
}
