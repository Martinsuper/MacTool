//
// ManagedPluginScope.swift
// MacTool 插件平台 · PluginKernel 模块 · Scope
//
// 运行作用域与统一资源回收（docs/plugin-implementation-tasks.md T09；
// docs/plugin-sdk-protocol.md 第 4、8.1 节；docs/plugin-development.md
// 第 6 节）：
// - 状态机 active → closing → closed；关闭幂等：重复 close 等待正在
//   进行的回收完成并返回同一份报告，无额外副作用；
// - 令牌跟踪：track(token:) 登记运行令牌，可关联释放器；关闭中或
//   已关闭时抛 `PluginError`（kind: invalidState）；关闭时按登记逆序
//   执行释放器，失败或超时计为残留并继续回收其余资源；
// - 任务跟踪：spawn(operation:)（T06 协议签名）为同步-异步内联执行：
//   spawn 在调用方任务内直接 await operation()，返回前经
//   beginTask/endTask 登记与核销，绝不把非逃逸参数塞进逃逸 Task；
//   协作取消经当前任务取消处理器实现（close 触发外部取消）；
//   spawnManagedTask 返回可取消句柄；关闭时向全部仍在运行的子任务
//   发送 cancel 并等待收敛（可注入清理期限，超时记残留）；
// - 回收观察者：按令牌类别与任务标识通知注入的记账/诊断钩子。
//
// 确定性收敛：所有"等待完成"均为两段式登记（先挂完成回调与期限，
// 再挂起等待），不轮询、不使用真实睡眠；期限调度由调用方注入。
//

import Foundation
import PluginSDK

// MARK: - 生命周期状态

/// 作用域生命周期状态。
public enum ManagedScopeLifecycleState: String, Sendable, Hashable, Codable {
    /// 接受登记与任务。
    case active
    /// 回收进行中：拒绝一切新增资源与任务。
    case closing
    /// 已关闭：close 幂等返回最近一次报告。
    case closed
}

// MARK: - 内部收敛闩锁

/// 内部收敛闩锁：计数归零或期限触发即放行。
/// 单等待者（回收路径专用）；等待者被取消时确定性放行，
/// 收敛结果由调用方复查记录状态。不轮询、不使用真实睡眠。
private final class AsyncCountdownLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int
    private var done = false
    private var continuation: CheckedContinuation<Void, Never>?

    /// 公开构造；count 为 0 时立即视为已放行。
    init(count: Int) {
        remaining = max(0, count)
        if remaining == 0 { done = true }
    }

    /// 完成一次计数；归零时放行（已放行/已超时后无副作用）。
    func signal() {
        lock.lock()
        guard !done else {
            lock.unlock()
            return
        }
        remaining -= 1
        guard remaining <= 0 else {
            lock.unlock()
            return
        }
        done = true
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume()
    }

    /// 期限触发：未放行时立即放行（幂等）。
    func fireTimeout() {
        lock.lock()
        guard !done else {
            lock.unlock()
            return
        }
        done = true
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume()
    }

    /// 等待放行；等待者自身被取消时立即放行。
    func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if done {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                if Task.isCancelled {
                    done = true
                    lock.unlock()
                    continuation.resume()
                    return
                }
                self.continuation = continuation
                lock.unlock()
            }
        } onCancel: { [weak self] in
            self?.releaseForCancellation()
        }
    }

    /// 取消路径：未放行时立即放行（幂等）。
    private func releaseForCancellation() {
        lock.lock()
        guard !done else {
            lock.unlock()
            return
        }
        done = true
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume()
    }
}

/// 释放器结果容器（线程安全一次写入）。
private final class ReleaserOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var succeeded = false

    func mark(_ value: Bool) {
        lock.lock()
        succeeded = value
        lock.unlock()
    }

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return succeeded
    }
}

/// 当前任务取消凭据：包装 `withUnsafeCurrentTask` 取得的
/// `UnsafeCurrentTask`（`UnsafeCurrentTask` 本身不 Sendable；
/// 该引用仅存用于从外部触发当前任务取消，生命周期由登记方约束，
/// 任务结束路径尽早解除引用）。
private struct CurrentTaskCanceller: @unchecked Sendable {
    let task: UnsafeCurrentTask

    /// 触发当前任务取消（幂等）。
    func cancel() {
        task.cancel()
    }
}

// MARK: - 受管作用域

/// 插件运行作用域的内核实现：令牌、任务与统一资源回收。
/// 线程安全（actor）；仅供 `PluginKernel` 内部与生命周期、路由、
/// 协调任务（T10/T11/T12）及测试使用。
public actor ManagedPluginScope: PluginScope {
    private struct TokenRecord {
        let token: ScopeTrackedToken
        var releaser: (@Sendable () async throws -> Void)?
    }

    /// 生命周期状态；close 幂等由状态机与 stored report 保证。
    public private(set) var state: ManagedScopeLifecycleState = .active

    private var tokenRecords: [ScopeTrackedToken: TokenRecord] = [:]
    /// 令牌登记顺序（关闭时按逆序释放）。
    private var tokenOrder: [ScopeTrackedToken] = []
    /// 活跃任务收敛记录（协作 spawn 与受管任务共用）。
    private var tasks: [ScopeTaskRecord] = []
    private var taskSequence = 0
    private var closeReport: ScopeCloseReport?
    private var closeWaiters: [CheckedContinuation<ScopeCloseReport, Never>] = []
    private let observer: (any ManagedScopeReclaimObserver)?

    /// 公开构造；可注入回收观察者（记账/诊断钩子）。
    public init(observer: (any ManagedScopeReclaimObserver)? = nil) {
        self.observer = observer
    }

    // MARK: 诊断

    /// 当前登记令牌数。
    public var trackedTokenCount: Int { tokenRecords.count }

    /// 当前活跃任务数（含协作 spawn 与受管任务）。
    public var activeTaskCount: Int { tasks.count }

    // MARK: 令牌登记

    /// 登记运行令牌；作用域正在关闭或已关闭时抛 `PluginError`
    /// （kind: invalidState）；重复登记同一令牌被拒绝。
    public func track(token: ScopeTrackedToken) async throws {
        guard state == .active else {
            throw PluginError.invalidState("作用域正在关闭或已关闭，拒绝登记令牌：\(token)")
        }
        guard tokenRecords[token] == nil else {
            throw PluginError.invalidState("令牌已登记，拒绝重复登记：\(token)")
        }
        tokenRecords[token] = TokenRecord(token: token, releaser: nil)
        tokenOrder.append(token)
        await observer?.scopeDidTrackToken(token)
    }

    /// 组合入口：登记令牌并关联释放器（关闭时按登记逆序执行）。
    public func track(
        token: ScopeTrackedToken,
        releaser: @escaping @Sendable () async throws -> Void
    ) async throws {
        try await track(token: token)
        try await registerReleaser(for: token, releaser: releaser)
    }

    /// 为已登记令牌关联（或替换）释放器；令牌未登记或作用域正在
    /// 关闭/已关闭时抛 `PluginError`（kind: invalidState）。
    public func registerReleaser(
        for token: ScopeTrackedToken,
        releaser: @escaping @Sendable () async throws -> Void
    ) async throws {
        guard state == .active else {
            throw PluginError.invalidState("作用域正在关闭或已关闭，拒绝关联释放器：\(token)")
        }
        guard tokenRecords[token] != nil else {
            throw PluginError.invalidState("令牌未登记，无法关联释放器：\(token)")
        }
        tokenRecords[token]?.releaser = releaser
    }

    // MARK: 任务

    /// 把后台工作纳入作用域跟踪（T06 `PluginScope` 协议签名）。
    /// 作用域正在关闭或已关闭时立即抛 `PluginError`
    /// （kind: invalidState）。
    /// 执行语义（同步-异步内联）：spawn 在调用方任务内 await
    /// operation()，operation 结束后才返回；登记与核销分别由
    /// beginTask / endTask 完成，非逃逸参数绝不进入逃逸 Task；
    /// 协作取消经当前任务取消处理器实现（close 统一触发外部取消，
    /// operation 必须响应取消并尽快返回）；operation 抛出的错误
    /// （含取消）在核销完成后向调用方重抛。
    public func spawn(operation: @Sendable () async throws -> Void) async throws {
        guard state == .active else {
            throw PluginError.invalidState("作用域正在关闭或已关闭，拒绝新增任务")
        }
        taskSequence += 1
        let identifier = "spawn-\(taskSequence)"
        // 先通知观察者再登记任务：保证"先记账、后核销"的顺序。
        await observer?.scopeDidSpawnTask(identifier: identifier)
        // 观察者通知存在挂起窗口：重检状态，防止关闭在窗口内进入后
        // 仍登记任务（登记必须发生在回收快照之前或被拒绝）。
        guard state == .active else {
            throw PluginError.invalidState("作用域正在关闭或已关闭，拒绝新增任务")
        }
        let record = beginTask(identifier: identifier)
        var operationError: Error?
        do {
            // 在非 actor 隔离上下文内联执行 operation（非逃逸参数不
            // 进入逃逸闭包）；await 挂起即释放 actor 隔离，
            // closeWithReport 可并发进入 actor 取消本任务并等待收敛。
            try await runCooperativeOperation(operation)
        } catch {
            operationError = error
        }
        // 尽早解除对当前任务的引用，再完成核销。
        record.clearCancelAction()
        await endTask(record)
        if let operationError {
            throw operationError
        }
    }

    /// 启动可取消的后台受管任务：任务登记到作用域，`close()` 时向
    /// 仍在运行的子任务发送 cancel 并等待收敛（期限超时记残留）。
    /// identifier 缺省时自动生成；返回句柄可用于协作取消与等待完成。
    @discardableResult
    public func spawnManagedTask(
        identifier: String? = nil,
        operation: @escaping @Sendable () async throws -> Void
    ) async throws -> ManagedScopeTask {
        guard state == .active else {
            throw PluginError.invalidState("作用域正在关闭或已关闭，拒绝新增任务")
        }
        taskSequence += 1
        let resolvedIdentifier = identifier ?? "task-\(taskSequence)"
        // 先通知观察者再登记任务（保证先记账、后核销的顺序）。
        await observer?.scopeDidSpawnTask(identifier: resolvedIdentifier)
        // 观察者通知存在挂起窗口：重检状态，防止关闭在窗口内进入后
        // 仍登记任务。
        guard state == .active else {
            throw PluginError.invalidState("作用域正在关闭或已关闭，拒绝新增任务")
        }
        let record = ScopeTaskRecord(identifier: resolvedIdentifier)
        let underlying = Task<Void, Never> { [self] in
            do { try await operation() } catch { /* 任务错误不外泄 */ }
            await finishRecord(record)
        }
        record.setCancelAction { underlying.cancel() }
        beginTask(record)
        let handle = ManagedScopeTask(
            identifier: resolvedIdentifier, record: record, underlying: underlying
        )
        return handle
    }

    // MARK: 关闭

    /// 关闭作用域（`PluginScope.close()`）；幂等：重复调用等待正在
    /// 进行的回收完成并返回最近一次报告，无额外副作用。
    public func close() async {
        _ = await closeWithReport()
    }

    /// 关闭作用域并返回回收报告；首次调用执行统一回收：
    /// 1) 取消全部仍在运行的子任务并等待收敛（提供期限时超时记残留）；
    /// 2) 按登记逆序执行令牌释放器（提供期限时单个释放器超时记残留），
    ///    失败或超时仍继续回收其他资源；
    /// 3) 聚合残留摘要并转入 closed 状态。
    /// 后续调用（含并发调用）返回同一份报告。
    public func closeWithReport(
        deadline: ScopeCleanupDeadline? = nil
    ) async -> ScopeCloseReport {
        switch state {
        case .closed:
            return closeReport ?? ScopeCloseReport(releasedCount: 0, residuals: [])
        case .closing:
            // 回收进行中：挂起等待其完成，返回同一份报告（幂等语义）。
            return await withCheckedContinuation { (continuation: CheckedContinuation<ScopeCloseReport, Never>) in
                closeWaiters.append(continuation)
            }
        case .active:
            state = .closing
            let report = await reclaim(deadline: deadline)
            state = .closed
            closeReport = report
            let waiters = closeWaiters
            closeWaiters.removeAll()
            for waiter in waiters { waiter.resume(returning: report) }
            return report
        }
    }

    // MARK: 内部实现（登记与核销）

    /// 登记协作 spawn 任务：创建记录、登记"取消当前任务"动作并加入
    /// 活跃表。`withUnsafeCurrentTask` 取得的当前任务引用经
    /// `CurrentTaskCanceller` 包装（仅用于从外部触发取消；任务在
    /// operation 存续期间一定存活，endTask 会尽早解除引用）。
    private func beginTask(identifier: String) -> ScopeTaskRecord {
        let record = ScopeTaskRecord(identifier: identifier)
        withUnsafeCurrentTask { currentTask in
            if let currentTask {
                let canceller = CurrentTaskCanceller(task: currentTask)
                record.setCancelAction { canceller.cancel() }
            }
        }
        tasks.append(record)
        return record
    }

    /// 登记受管任务记录并加入活跃表（取消动作已在调用方设置）。
    private func beginTask(_ record: ScopeTaskRecord) {
        tasks.append(record)
    }

    /// 在非 actor 隔离上下文执行协作 operation（nonisolated，不占用
    /// `ManagedPluginScope` actor，closeWithReport 可并发进入 actor
    /// 取消并等待收敛）；非逃逸参数仅在调用栈内使用，不存储、不逃逸。
    private nonisolated func runCooperativeOperation(
        _ operation: @Sendable () async throws -> Void
    ) async throws {
        try await operation()
    }

    /// 任务完成核销：先通知观察者，再标记收敛记录完成并移出活跃表。
    /// 顺序保证：close 收敛闩锁在记账钩子完成之后才放行，
    /// close 返回时该任务的资源核销通知必已送达。
    private func endTask(_ record: ScopeTaskRecord) async {
        await finishRecord(record)
    }

    /// 任务完成核销（受管任务与协作 spawn 共用）。
    private func finishRecord(_ record: ScopeTaskRecord) async {
        await observer?.scopeDidFinishTask(
            identifier: record.identifier, timedOut: false
        )
        record.finish()
        tasks.removeAll { $0 === record }
    }

    // MARK: 内部实现（统一回收）

    /// 统一回收：任务收敛 → 逆序释放令牌 → 汇总报告。
    private func reclaim(deadline: ScopeCleanupDeadline?) async -> ScopeCloseReport {
        var residualCounts: [String: Int64] = [:]
        var releasedTokenCount = 0
        var convergedTaskCount = 0

        // 1) 请求取消全部子任务并等待收敛（两段式登记保证确定性）。
        //    取消经各记录的取消动作触发：受管任务取消底层 Task，
        //    协作 spawn 取消当前调用方任务（operation 内联执行）。
        let taskSnapshot = tasks
        for record in taskSnapshot { record.requestCancel() }
        let runningRecords = taskSnapshot.filter { !$0.isFinished }
        if !runningRecords.isEmpty {
            let latch = AsyncCountdownLatch(count: runningRecords.count)
            for record in runningRecords {
                record.addFinishCallback { latch.signal() }
            }
            var timer: (any ScopeDeadlineHandle)?
            if let deadline {
                timer = deadline.schedule(
                    deadline.milliseconds, "taskConvergence"
                ) { latch.fireTimeout() }
            }
            await latch.wait()
            timer?.cancel()
            let unconverged = runningRecords.filter { !$0.isFinished }
            convergedTaskCount = runningRecords.count - unconverged.count
            if !unconverged.isEmpty {
                residualCounts[ScopeTokenKind.task.rawValue, default: 0]
                    += Int64(unconverged.count)
                for record in unconverged {
                    await observer?.scopeDidFinishTask(
                        identifier: record.identifier, timedOut: true
                    )
                }
            }
        }

        // 2) 按登记逆序执行令牌释放器；失败或超时计为残留并继续。
        let orderedTokens = tokenOrder
        for token in orderedTokens.reversed() {
            guard let record = tokenRecords[token] else { continue }
            if let releaser = record.releaser {
                if await runReleaser(releaser, token: token, deadline: deadline) {
                    releasedTokenCount += 1
                    tokenRecords.removeValue(forKey: token)
                    await observer?.scopeDidReleaseToken(token)
                } else {
                    residualCounts[token.kind.rawValue, default: 0] += 1
                    await observer?.scopeDidResidualToken(token)
                }
            } else {
                releasedTokenCount += 1
                tokenRecords.removeValue(forKey: token)
                await observer?.scopeDidReleaseToken(token)
            }
        }
        tokenRecords.removeAll()
        tokenOrder.removeAll()
        tasks.removeAll()

        return ScopeCloseReport(
            releasedCount: releasedTokenCount + convergedTaskCount,
            residuals: ScopeCloseReport.summarize(residualCounts)
        )
    }

    /// 执行单个释放器；提供期限时与期限竞速，超时未完成按未回收处理
    /// （尽力取消该释放器任务，结果仍记为残留）。
    private func runReleaser(
        _ releaser: @escaping @Sendable () async throws -> Void,
        token: ScopeTrackedToken,
        deadline: ScopeCleanupDeadline?
    ) async -> Bool {
        guard let deadline else {
            do { try await releaser(); return true } catch { return false }
        }
        let outcome = ReleaserOutcome()
        let record = ScopeTaskRecord(identifier: "releaser-\(token.identifier)")
        let job = Task<Void, Never> {
            do {
                try await releaser()
                outcome.mark(true)
            } catch {
                outcome.mark(false)
            }
            record.finish()
        }
        // 两段式登记（先挂完成回调与期限定时器，再挂起等待），
        // 保证测试可用屏障/虚拟时钟确定性推进。
        let latch = AsyncCountdownLatch(count: 1)
        record.addFinishCallback { latch.signal() }
        let timer = deadline.schedule(
            deadline.milliseconds, "releaser-\(token.identifier)"
        ) { latch.fireTimeout() }
        await latch.wait()
        timer.cancel()
        let finished = record.isFinished
        if !finished { job.cancel() }
        return finished && outcome.value
    }
}
