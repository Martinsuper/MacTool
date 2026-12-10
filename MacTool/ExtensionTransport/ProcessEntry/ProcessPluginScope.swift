//
// ProcessPluginScope.swift
// MacTool 插件平台 · ExtensionTransport 模块 · ProcessEntry
//
// 进程侧运行作用域（T19；docs/plugin-sdk-protocol.md 第 4 节、
// docs/plugin-development.md 第 6 节）：
// - PluginScope 协议面：track(token:) 登记令牌、spawn(operation:)
//   内联执行并登记任务、close() 幂等关闭后拒绝新增；
// - 扩展面：track(token:releaser:) 关联释放器（关闭时逆序执行）、
//   spawnManagedTask(identifier:operation:) 登记可取消后台任务
//   （关闭时统一取消并等待收敛），供插件在进程侧持有租约/任务；
// - 部分激活失败回滚、停用与 stdin EOF 都经由本作用域统一回收：
//   先取消全部后台任务并等待收敛，再逆序执行令牌释放器，释放器
//   失败计为残留（kind + count）继续回收其余资源；
// - closeWithReport() 返回回收报告（releasedCount + residuals），
//   残留非空时外部执行器不得重新使用该实例（第 8.1 节）。
//

import Foundation
import PluginSDK

// MARK: - 回收报告

/// 进程作用域回收报告：成功回收计数与残留摘要。
public struct ProcessScopeCloseReport: Sendable, Equatable {
    /// 已回收的令牌与已收敛任务总数。
    public let releasedCount: Int
    /// 残留资源种类与数量（仅列种类与数量，不含标识）。
    public let residuals: [ResourceResidualSummary]

    /// 公开构造。
    public init(releasedCount: Int, residuals: [ResourceResidualSummary]) {
        self.releasedCount = releasedCount
        self.residuals = residuals
    }

    /// 是否干净回收（无残留）。
    public var isClean: Bool { residuals.isEmpty }
}

// MARK: - 内部任务记录与收敛闩锁

/// 作用域任务记录盒：取消动作 + 完成回调 + 完成标记（锁保护）。
private final class ProcessScopeTaskRecord: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var cancelAction: (@Sendable () -> Void)?
    private var finishCallbacks: [@Sendable () -> Void] = []

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    func setCancelAction(_ action: @escaping @Sendable () -> Void) {
        lock.lock()
        let alreadyFinished = finished
        if !alreadyFinished { cancelAction = action }
        lock.unlock()
        if alreadyFinished { action() }
    }

    func requestCancel() {
        lock.lock()
        let action = cancelAction
        lock.unlock()
        action?()
    }

    func addFinishCallback(_ callback: @escaping @Sendable () -> Void) {
        lock.lock()
        if finished {
            lock.unlock()
            callback()
            return
        }
        finishCallbacks.append(callback)
        lock.unlock()
    }

    func finish() {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let callbacks = finishCallbacks
        finishCallbacks.removeAll()
        cancelAction = nil
        lock.unlock()
        for callback in callbacks { callback() }
    }
}

/// 当前任务取消凭据：包装 UnsafeCurrentTask（本身非 Sendable，
/// 仅存用于从外部触发当前任务取消，任务存续期内引用有效）。
private struct ProcessCurrentTaskCanceller: @unchecked Sendable {
    let task: UnsafeCurrentTask
    func cancel() { task.cancel() }
}

/// 计数收敛闩锁：全部任务完成时放行（单等待者，回收路径专用）。
private final class ProcessScopeLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int
    private var done = false
    private var continuation: CheckedContinuation<Void, Never>?

    init(count: Int) {
        remaining = max(0, count)
        if remaining == 0 { done = true }
    }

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
            self?.signal()
        }
    }
}

// MARK: - 进程作用域

/// 插件进程运行作用域：令牌、后台任务与统一回收（actor）。
public actor ProcessPluginScope: PluginScope {
    private enum ScopePhase: Sendable {
        case active
        case closing
        case closed
    }

    private struct TokenRecord {
        let token: ScopeTrackedToken
        var releaser: (@Sendable () async throws -> Void)?
    }

    private var phase: ScopePhase = .active
    private var tokenRecords: [ScopeTrackedToken: TokenRecord] = [:]
    private var tokenOrder: [ScopeTrackedToken] = []
    private var tasks: [String: ProcessScopeTaskRecord] = [:]
    private var taskSequence = 0
    private var closeReport: ProcessScopeCloseReport?
    private var closeWaiters: [CheckedContinuation<ProcessScopeCloseReport, Never>] = []

    /// 公开构造。
    public init() {}

    // MARK: 诊断

    /// 当前登记令牌数。
    public var trackedTokenCount: Int { tokenRecords.count }

    /// 当前活跃任务数。
    public var activeTaskCount: Int { tasks.count }

    /// 作用域是否已关闭（含关闭中）。
    public var isClosed: Bool { phase != .active }

    // MARK: PluginScope

    /// 登记运行令牌；关闭中或已关闭时抛 PluginError（kind: invalidState）；
    /// 同一令牌重复登记拒绝。
    public func track(token: ScopeTrackedToken) async throws {
        guard phase == .active else {
            throw PluginError.invalidState("进程作用域正在关闭或已关闭，拒绝登记令牌：\(token)")
        }
        guard tokenRecords[token] == nil else {
            throw PluginError.invalidState("令牌已登记，拒绝重复登记：\(token)")
        }
        tokenRecords[token] = TokenRecord(token: token, releaser: nil)
        tokenOrder.append(token)
    }

    /// 把后台工作纳入作用域跟踪（协议签名）：在调用方任务内联执行，
    /// 执行期间登记，返回前核销；关闭时经外部取消协作终止。
    /// operation 抛出的错误（含取消）在核销完成后向调用方重抛。
    public func spawn(operation: @Sendable () async throws -> Void) async throws {
        guard phase == .active else {
            throw PluginError.invalidState("进程作用域正在关闭或已关闭，拒绝新增任务")
        }
        taskSequence += 1
        let identifier = "spawn-\(taskSequence)"
        let record = ProcessScopeTaskRecord()
        withUnsafeCurrentTask { currentTask in
            if let currentTask {
                let canceller = ProcessCurrentTaskCanceller(task: currentTask)
                record.setCancelAction { canceller.cancel() }
            }
        }
        tasks[identifier] = record
        do {
            try await operation()
        } catch {
            tasks.removeValue(forKey: identifier)
            record.finish()
            throw error
        }
        tasks.removeValue(forKey: identifier)
        record.finish()
    }

    /// 关闭作用域（幂等）：重复调用等待正在进行的回收完成并返回
    /// 同一份报告，无额外副作用。关闭后 track/spawn 拒绝新增。
    public func close() async {
        _ = await closeWithReport()
    }

    // MARK: 扩展面（释放器与受管后台任务）

    /// 登记令牌并关联释放器：关闭时按登记逆序执行释放器；
    /// 释放器抛错计为残留并继续回收其余资源。登记与关联原子完成。
    public func track(
        token: ScopeTrackedToken,
        releaser: @escaping @Sendable () async throws -> Void
    ) async throws {
        guard phase == .active else {
            throw PluginError.invalidState("进程作用域正在关闭或已关闭，拒绝登记令牌：\(token)")
        }
        guard tokenRecords[token] == nil else {
            throw PluginError.invalidState("令牌已登记，拒绝重复登记：\(token)")
        }
        tokenRecords[token] = TokenRecord(token: token, releaser: releaser)
        tokenOrder.append(token)
    }

    /// 为已登记令牌关联（或替换）释放器；未登记或已关闭时抛错。
    public func registerReleaser(
        for token: ScopeTrackedToken,
        releaser: @escaping @Sendable () async throws -> Void
    ) async throws {
        guard phase == .active else {
            throw PluginError.invalidState("进程作用域正在关闭或已关闭，拒绝关联释放器：\(token)")
        }
        guard tokenRecords[token] != nil else {
            throw PluginError.invalidState("令牌未登记，无法关联释放器：\(token)")
        }
        tokenRecords[token]?.releaser = releaser
    }

    /// 启动受管后台任务：登记到作用域，close() 时统一取消并等待收敛。
    /// 返回任务标识；operation 错误不外泄（完成即核销）。
    @discardableResult
    public func spawnManagedTask(
        identifier: String? = nil,
        operation: @escaping @Sendable () async throws -> Void
    ) async throws -> String {
        guard phase == .active else {
            throw PluginError.invalidState("进程作用域正在关闭或已关闭，拒绝新增任务")
        }
        taskSequence += 1
        let resolvedIdentifier = identifier ?? "task-\(taskSequence)"
        guard tasks[resolvedIdentifier] == nil else {
            throw PluginError.invalidState("任务标识已登记，拒绝重复：\(resolvedIdentifier)")
        }
        let record = ProcessScopeTaskRecord()
        tasks[resolvedIdentifier] = record
        let task = Task.detached { [self] in
            do { try await operation() } catch { /* 后台任务错误不外泄 */ }
            await self.finishManagedTask(resolvedIdentifier)
        }
        record.setCancelAction { task.cancel() }
        return resolvedIdentifier
    }

    // MARK: 关闭与回收报告

    /// 关闭并返回回收报告；首次调用执行统一回收：
    /// 1) 取消全部后台任务并等待收敛；
    /// 2) 按登记逆序执行令牌释放器（失败计残留、继续其余）；
    /// 3) 聚合残留摘要。后续/并发调用返回同一份报告。
    public func closeWithReport() async -> ProcessScopeCloseReport {
        switch phase {
        case .closed:
            return closeReport ?? ProcessScopeCloseReport(releasedCount: 0, residuals: [])
        case .closing:
            return await withCheckedContinuation { (continuation: CheckedContinuation<ProcessScopeCloseReport, Never>) in
                closeWaiters.append(continuation)
            }
        case .active:
            phase = .closing
            let report = await reclaim()
            phase = .closed
            closeReport = report
            let waiters = closeWaiters
            closeWaiters.removeAll()
            for waiter in waiters { waiter.resume(returning: report) }
            return report
        }
    }

    // MARK: 内部实现

    private func finishManagedTask(_ identifier: String) {
        guard let record = tasks.removeValue(forKey: identifier) else { return }
        record.finish()
    }

    private func reclaim() async -> ProcessScopeCloseReport {
        var residualCounts: [String: Int64] = [:]
        var releasedCount = 0

        // 1) 取消全部仍在运行的后台/内联任务并等待收敛。
        let taskSnapshot = Array(tasks.values)
        for record in taskSnapshot { record.requestCancel() }
        let runningRecords = taskSnapshot.filter { !$0.isFinished }
        if !runningRecords.isEmpty {
            let latch = ProcessScopeLatch(count: runningRecords.count)
            for record in runningRecords {
                record.addFinishCallback { latch.signal() }
            }
            await latch.wait()
            for record in runningRecords where !record.isFinished {
                residualCounts[ScopeTokenKind.task.rawValue, default: 0] += 1
            }
            releasedCount += runningRecords.count
                - runningRecords.filter { !$0.isFinished }.count
        }

        // 2) 按登记逆序执行令牌释放器；失败计残留并继续。
        for token in tokenOrder.reversed() {
            guard let record = tokenRecords[token] else { continue }
            if let releaser = record.releaser {
                do {
                    try await releaser()
                    releasedCount += 1
                } catch {
                    residualCounts[token.kind.rawValue, default: 0] += 1
                }
            } else {
                releasedCount += 1
            }
            tokenRecords.removeValue(forKey: token)
        }
        tokenRecords.removeAll()
        tokenOrder.removeAll()
        tasks.removeAll()

        // 3) 聚合残留摘要（仅种类与数量，按种类名排序）。
        let residuals = residualCounts.keys.sorted().compactMap { kind -> ResourceResidualSummary? in
            guard let count = residualCounts[kind] else { return nil }
            return try? ResourceResidualSummary(
                json: .object([
                    "kind": .string(kind),
                    "count": .number(.int(count))
                ]),
                path: .root
            )
        }
        return ProcessScopeCloseReport(releasedCount: releasedCount, residuals: residuals)
    }
}
