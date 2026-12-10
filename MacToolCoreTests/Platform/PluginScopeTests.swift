//
// PluginScopeTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T09 作用域与统一资源回收单元测试（docs/plugin-implementation-tasks.md
// T09；docs/plugin-development.md 第 6、10 节）：
// - close() 幂等：连续与并发重复调用只回收一次、均返回同一份报告；
// - 关闭中/关闭后拒绝：track / spawn / spawnManagedTask /
//   registerReleaser 全部抛 PluginError(kind: .invalidState)；
// - 部分激活失败模拟：多类令牌 + 阻塞在 TaskBarrier 的受管/协作任务，
//   closeWithReport() 后令牌全部释放、任务取消并收敛、
//   ResourceCounter.assertNoLeaks() 归零；
// - 残留报告：释放器显式失败、任务忽略取消（期限超时）、释放器超时
//   均在 residuals 中按类别与数量准确列出（isClean == false）。
// 时间推进全部使用 T07 TestKit VirtualClock 与 TaskBarrier，
// 严禁真实 Task.sleep 与轮询。
//

import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 测试辅助

/// 线程安全整数计数器（记录释放器执行次数）。
final class ScopeReleaseCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

/// 回收观察者：把作用域事件映射到 T07 ResourceCounter 记账
/// （ScopeTokenKind → TrackedResourceCategory）。
final class CounterScopeObserver: ManagedScopeReclaimObserver, @unchecked Sendable {
    let counter: ResourceCounter

    init(counter: ResourceCounter) {
        self.counter = counter
    }

    private func category(for kind: ScopeTokenKind) -> TrackedResourceCategory {
        switch kind {
        case .listener: return .subscription
        case .hotkey: return .hotkey
        case .window: return .window
        case .lease: return .lease
        case .task: return .task
        }
    }

    func scopeDidTrackToken(_ token: ScopeTrackedToken) async {
        counter.acquire(category(for: token.kind), identifier: token.identifier)
    }

    func scopeDidReleaseToken(_ token: ScopeTrackedToken) async {
        counter.release(category(for: token.kind), identifier: token.identifier)
    }

    func scopeDidResidualToken(_ token: ScopeTrackedToken) async {
        // 残留：记账保持不释放（即视为泄漏事实）。
    }

    func scopeDidSpawnTask(identifier: String?) async {
        counter.acquire(.task, identifier: identifier ?? "task")
    }

    func scopeDidFinishTask(identifier: String?, timedOut: Bool) async {
        // 超时残留期间保持记账；任务此后自行完成时正常核销。
        if !timedOut {
            counter.release(.task, identifier: identifier ?? "task")
        }
    }
}

/// 一次性续体容器：供测试放行"忽略取消"的挂起任务/释放器。
final class ContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?

    func store(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    func resume() {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume()
    }
}

/// 虚拟时钟期限句柄包装。
struct VirtualDeadlineHandle: ScopeDeadlineHandle {
    let timer: VirtualTimerHandle

    func cancel() {
        timer.cancel()
    }
}

// MARK: - 测试主体

final class PluginScopeTests: XCTestCase {
    // MARK: 夹具

    /// 构造令牌。
    private func makeToken(
        _ kind: ScopeTokenKind, _ identifier: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> ScopeTrackedToken {
        do {
            return try ScopeTrackedToken(kind: kind, identifier: identifier)
        } catch {
            XCTFail("令牌构造失败：\(error)", file: file, line: line)
            throw error
        }
    }

    /// 断言错误为 PluginError(kind: .invalidState)。
    private func assertInvalidState(
        _ error: Error, _ message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let pluginError = error as? PluginError else {
            XCTFail("\(message)：非 PluginError：\(error)", file: file, line: line)
            return
        }
        XCTAssertEqual(pluginError.kind, .invalidState, message, file: file, line: line)
    }

    /// 构造注入虚拟时钟与屏障的清理期限：注册定时器后向屏障登记到达，
    /// 测试以 waitForArrivals 确定性地确认"期限已注册"再推进时钟。
    private func makeDeadline(
        clock: VirtualClock, barrier: TaskBarrier, milliseconds: Int64 = 250
    ) -> ScopeCleanupDeadline {
        ScopeCleanupDeadline(milliseconds: milliseconds) { delay, label, fire in
            let timer = clock.scheduleTimer(
                afterMilliseconds: delay, identifier: label, callback: fire
            )
            barrier.arrive(at: label)
            return VirtualDeadlineHandle(timer: timer)
        }
    }

    // MARK: close 幂等

    func testCloseIsIdempotentAcrossSequentialAndConcurrentCalls() async throws {
        let scope = ManagedPluginScope()
        let releaseCounter = ScopeReleaseCounter()
        let kinds: [ScopeTokenKind] = [.listener, .hotkey, .window, .lease]
        for (index, kind) in kinds.enumerated() {
            try await scope.track(
                token: makeToken(kind, "idempotent-\(kind.rawValue)-\(index)"),
                releaser: { releaseCounter.increment() }
            )
        }

        let firstReport = await scope.closeWithReport()
        XCTAssertTrue(firstReport.isClean)
        XCTAssertEqual(firstReport.releasedCount, 4)
        XCTAssertTrue(firstReport.residuals.isEmpty)

        // 并发重复 close：全部等待同一次回收完成，返回同一份报告。
        var concurrentReports: [ScopeCloseReport] = []
        await withTaskGroup(of: ScopeCloseReport.self) { group in
            for _ in 0..<8 {
                group.addTask { await scope.closeWithReport() }
            }
            for await report in group {
                concurrentReports.append(report)
            }
        }
        XCTAssertEqual(concurrentReports.count, 8)
        for report in concurrentReports {
            XCTAssertEqual(report, firstReport)
        }
        // 协议 close() 与再次 closeWithReport 均安全返回同一结果。
        await scope.close()
        let againReport = await scope.closeWithReport()
        XCTAssertEqual(againReport, firstReport)
        // 每个释放器只执行一次。
        XCTAssertEqual(releaseCounter.value, 4)
    }

    // MARK: 关闭后拒绝新增

    func testRejectsAllRegistrationsAfterClose() async throws {
        let scope = ManagedPluginScope()
        try await scope.track(token: makeToken(.lease, "closed-scope-lease"))

        _ = await scope.close()

        do {
            try await scope.track(token: makeToken(.hotkey, "after-close-hotkey"))
            XCTFail("关闭后 track 应被拒绝")
        } catch {
            assertInvalidState(error, "关闭后 track 应抛 invalidState")
        }
        do {
            try await scope.spawn {}
            XCTFail("关闭后 spawn 应被拒绝")
        } catch {
            assertInvalidState(error, "关闭后 spawn 应抛 invalidState")
        }
        do {
            _ = try await scope.spawnManagedTask {}
            XCTFail("关闭后 spawnManagedTask 应被拒绝")
        } catch {
            assertInvalidState(error, "关闭后 spawnManagedTask 应抛 invalidState")
        }
        do {
            try await scope.registerReleaser(
                for: makeToken(.window, "after-close-window"), releaser: {}
            )
            XCTFail("关闭后 registerReleaser 应被拒绝")
        } catch {
            assertInvalidState(error, "关闭后 registerReleaser 应抛 invalidState")
        }
        let finalState = await scope.state
        XCTAssertEqual(finalState, .closed)
    }

    // MARK: 登记边界

    func testRejectsDuplicateTokenAndReleaserForUntrackedToken() async throws {
        let scope = ManagedPluginScope()
        let token = try makeToken(.lease, "dup-lease")
        try await scope.track(token: token, releaser: {})

        do {
            try await scope.track(token: token)
            XCTFail("重复登记同一令牌应被拒绝")
        } catch {
            assertInvalidState(error, "重复登记应抛 invalidState")
        }
        do {
            try await scope.registerReleaser(
                for: makeToken(.window, "untracked-window"), releaser: {}
            )
            XCTFail("未登记令牌关联释放器应被拒绝")
        } catch {
            assertInvalidState(error, "未登记令牌应抛 invalidState")
        }
    }

    // MARK: 关闭中拒绝新增

    func testRejectsRegistrationsWhileClosing() async throws {
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "closing-window")
        let deadline = makeDeadline(clock: clock, barrier: barrier)
        let scope = ManagedPluginScope()
        let hangBox = ContinuationBox()
        try await scope.track(
            token: makeToken(.lease, "closing-window-lease"),
            releaser: {
                await withCheckedContinuation {
                    (continuation: CheckedContinuation<Void, Never>) in
                    hangBox.store(continuation)
                }
            }
        )

        let closeTask = Task<ScopeCloseReport, Never> {
            await scope.closeWithReport(deadline: deadline)
        }
        // 确认释放器期限已注册（close 进入 closing 状态）。
        try await barrier.waitForArrivals(1, at: "releaser-closing-window-lease")

        let closingState = await scope.state
        XCTAssertEqual(closingState, .closing)
        do {
            try await scope.track(token: makeToken(.hotkey, "closing-hotkey"))
            XCTFail("closing 状态 track 应被拒绝")
        } catch {
            assertInvalidState(error, "closing 状态应抛 invalidState")
        }
        do {
            try await scope.spawn {}
            XCTFail("closing 状态 spawn 应被拒绝")
        } catch {
            assertInvalidState(error, "closing 状态应抛 invalidState")
        }
        do {
            _ = try await scope.spawnManagedTask {}
            XCTFail("closing 状态 spawnManagedTask 应被拒绝")
        } catch {
            assertInvalidState(error, "closing 状态应抛 invalidState")
        }

        // 收尾：放行释放器，回收完成。
        hangBox.resume()
        let report = await closeTask.value
        XCTAssertTrue(report.isClean)
        let closedState = await scope.state
        XCTAssertEqual(closedState, .closed)
    }

    // MARK: 部分激活失败 → 完整回收

    func testPartialActivationFailureReleasesTokensAndTasks() async throws {
        let counter = ResourceCounter()
        let scope = ManagedPluginScope(observer: CounterScopeObserver(counter: counter))
        let barrier = TaskBarrier(name: "scope-activation")

        let registered: [(ScopeTokenKind, String)] = [
            (.listener, "activate-listener"),
            (.hotkey, "activate-hotkey"),
            (.window, "activate-window"),
            (.lease, "activate-lease")
        ]
        for (kind, identifier) in registered {
            try await scope.track(
                token: makeToken(kind, identifier),
                releaser: {}
            )
        }
        // 受管阻塞任务：卡在任务屏障（激活中断模拟）。
        let managed = try await scope.spawnManagedTask(
            identifier: "managed-activate"
        ) {
            try await barrier.arriveAndWait(at: "activate")
        }
        // 协作 spawn 任务：spawn 内联执行 operation（返回前 operation
        // 必须先结束），包一层 Task 纳入跟踪后再等待屏障到达。
        let spawnedTask = Task {
            try await scope.spawn {
                try await barrier.arriveAndWait(at: "activate")
            }
        }

        try await barrier.waitForArrivals(2, at: "activate")
        let activeCount = await scope.activeTaskCount
        XCTAssertEqual(activeCount, 2)
        let tokenCount = await scope.trackedTokenCount
        XCTAssertEqual(tokenCount, 4)

        let report = await scope.closeWithReport()
        XCTAssertTrue(report.isClean)
        XCTAssertEqual(report.releasedCount, 6) // 4 令牌 + 2 任务
        let drainedCount = await scope.activeTaskCount
        XCTAssertEqual(drainedCount, 0)
        XCTAssertTrue(managed.isFinished)
        // 所有令牌释放、任务取消并收敛：计数器归零。
        try counter.assertNoLeaks()
        // 收尾：等待协作 spawn 包装任务收敛（close 触发取消后结束，
        // 关闭取消以 CancellationError 重抛给调用方，测试予以吞没）。
        _ = try? await spawnedTask.value
    }

    // MARK: 残留报告 · 释放器显式失败

    func testResidualReportedWhenReleaserFails() async throws {
        let counter = ResourceCounter()
        let scope = ManagedPluginScope(observer: CounterScopeObserver(counter: counter))
        try await scope.track(
            token: makeToken(.lease, "failing-lease"),
            releaser: { throw PluginError.invalidState("释放器显式失败") }
        )
        try await scope.track(
            token: makeToken(.hotkey, "good-hotkey"),
            releaser: {}
        )

        let report = await scope.closeWithReport()
        XCTAssertFalse(report.isClean)
        XCTAssertEqual(report.releasedCount, 1) // good-hotkey 成功
        XCTAssertEqual(report.residuals.count, 1)
        XCTAssertEqual(report.residuals.first?.kind, "lease")
        XCTAssertEqual(report.residuals.first?.count, 1)
        // 观察者语义：成功令牌核销，残留令牌保持记账。
        XCTAssertEqual(counter.activeCount(.hotkey), 0)
        XCTAssertEqual(counter.activeCount(.lease), 1)
        XCTAssertEqual(counter.inspectLeaks().identifiers(for: .lease), ["failing-lease"])
    }

    // MARK: 残留报告 · 任务忽略取消（期限超时）

    func testResidualReportedWhenTaskIgnoresCancellation() async throws {
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "scope-deadline")
        let deadline = makeDeadline(clock: clock, barrier: barrier)
        let scope = ManagedPluginScope()
        let stubbornBox = ContinuationBox()
        try await scope.track(
            token: makeToken(.hotkey, "deadline-hotkey"), releaser: {}
        )
        let stubborn = try await scope.spawnManagedTask(
            identifier: "stubborn-task"
        ) {
            barrier.arrive(at: "stubborn-started")
            await withCheckedContinuation {
                (continuation: CheckedContinuation<Void, Never>) in
                stubbornBox.store(continuation)
            }
        }
        try await barrier.waitForArrivals(1, at: "stubborn-started")

        let closeTask = Task<ScopeCloseReport, Never> {
            await scope.closeWithReport(deadline: deadline)
        }
        // 确认任务收敛期限已注册，再推进虚拟时钟触发超时。
        try await barrier.waitForArrivals(1, at: "taskConvergence")
        clock.advance(toMilliseconds: 250)

        let report = await closeTask.value
        XCTAssertFalse(report.isClean)
        XCTAssertEqual(report.releasedCount, 1) // deadline-hotkey 成功
        XCTAssertEqual(report.residuals.count, 1)
        XCTAssertEqual(report.residuals.first?.kind, "task")
        XCTAssertEqual(report.residuals.first?.count, 1)
        XCTAssertFalse(stubborn.isFinished)

        // 收尾：放行顽固任务，让其完成并核销记账（不悬挂测试资源）。
        stubbornBox.resume()
        try await stubborn.waitForCompletion()
        XCTAssertTrue(stubborn.isFinished)
    }

    // MARK: 残留报告 · 释放器超时

    func testResidualReportedWhenReleaserTimesOut() async throws {
        let clock = VirtualClock()
        let barrier = TaskBarrier(name: "releaser-deadline")
        let deadline = makeDeadline(clock: clock, barrier: barrier)
        let scope = ManagedPluginScope()
        let hangBox = ContinuationBox()
        try await scope.track(
            token: makeToken(.lease, "hanging-releaser"),
            releaser: {
                await withCheckedContinuation {
                    (continuation: CheckedContinuation<Void, Never>) in
                    hangBox.store(continuation)
                }
            }
        )
        try await scope.track(
            token: makeToken(.window, "good-window"), releaser: {}
        )

        let closeTask = Task<ScopeCloseReport, Never> {
            await scope.closeWithReport(deadline: deadline)
        }
        try await barrier.waitForArrivals(1, at: "releaser-hanging-releaser")
        clock.advance(toMilliseconds: 250)

        let report = await closeTask.value
        XCTAssertFalse(report.isClean)
        XCTAssertEqual(report.releasedCount, 1) // good-window 成功
        XCTAssertEqual(report.residuals.count, 1)
        XCTAssertEqual(report.residuals.first?.kind, "lease")
        XCTAssertEqual(report.residuals.first?.count, 1)

        // 收尾：放行悬挂的释放器任务。
        hangBox.resume()
    }

    // MARK: 受管任务句柄

    func testManagedTaskCancelConvergesImmediately() async throws {
        let scope = ManagedPluginScope()
        let barrier = TaskBarrier(name: "manual-cancel")
        let managed = try await scope.spawnManagedTask(
            identifier: "cancellable-task"
        ) {
            try await barrier.arriveAndWait(at: "manual")
        }
        let spawnedCount = await scope.activeTaskCount
        XCTAssertEqual(spawnedCount, 1)

        managed.cancel()
        do {
            try await managed.waitForCompletion()
        } catch {
            XCTFail("等待已完成收敛的任务不应抛错：\(error)")
        }
        XCTAssertTrue(managed.isFinished)
        let drainedCount = await scope.activeTaskCount
        XCTAssertEqual(drainedCount, 0)
    }
}
