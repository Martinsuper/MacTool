//
// ManagedScopeTask.swift
// MacTool 插件平台 · PluginKernel 模块 · Scope
//
// 受管任务句柄与内部收敛记录（docs/plugin-implementation-tasks.md T09；
// docs/plugin-sdk-protocol.md 第 4 节：禁止无归属任务）：
// - ScopeTaskRecord（internal）：任务完成的等待者与回调登记；等待者
//   可被任务取消确定性唤醒，完成回调用于收敛闩锁与记账钩子；
// - ManagedScopeTask（public）：spawnManagedTask 返回的句柄，可请求
//   协作取消并等待完成；任务错误不外泄（关闭回收语义）。
//

import Foundation
import PluginSDK

// MARK: - 内部收敛记录

/// 受管任务的收敛记录：完成状态、等待者与完成回调。
/// 全部状态由内部互斥锁保护，可从任意并发域调用。
final class ScopeTaskRecord: @unchecked Sendable {
    /// 任务在作用域内的唯一标识（诊断与记账）。
    let identifier: String

    private let lock = NSLock()
    private var finished = false
    private var cancelAction: (@Sendable () -> Void)?
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var finishCallbacks: [@Sendable () -> Void] = []

    /// 公开构造。
    init(identifier: String) {
        self.identifier = identifier
    }

    /// 登记取消动作（协作 spawn 任务：取消当前任务；受管任务：
    /// 取消底层 Task）。登记时记录须未完成。
    func setCancelAction(_ action: @escaping @Sendable () -> Void) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        cancelAction = action
        lock.unlock()
    }

    /// 清除取消动作（任务结束路径尽早调用，解除对当前任务的引用）。
    func clearCancelAction() {
        lock.lock()
        cancelAction = nil
        lock.unlock()
    }

    /// 回收路径请求取消：取走并执行取消动作（至多一次，幂等安全）。
    func requestCancel() {
        lock.lock()
        let action = cancelAction
        cancelAction = nil
        lock.unlock()
        action?()
    }

    /// 任务是否已完成。
    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    /// 等待任务完成；等待者自身被取消时确定性提前返回
    /// （抛 `CancellationError`，与 TaskBarrier 语义一致）。
    func waitForFinish() async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                defer { lock.unlock() }
                if finished {
                    continuation.resume(returning: ())
                    return
                }
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters[waiterID] = continuation
            }
        } onCancel: { [weak self] in
            self?.cancelWaiter(id: waiterID)
        }
    }

    /// 登记完成回调；记录已完成时立即同步调用回调。
    /// 完成路径在锁外逐个调用回调，回调内部不得再调用本记录方法。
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

    /// 标记完成：唤醒全部等待者并逐个调用完成回调（幂等）。
    func finish() {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        cancelAction = nil
        let pendingWaiters = Array(waiters.values)
        waiters.removeAll()
        let callbacks = finishCallbacks
        finishCallbacks.removeAll()
        lock.unlock()

        for continuation in pendingWaiters { continuation.resume(returning: ()) }
        for callback in callbacks { callback() }
    }

    /// 取消指定等待者（仅唤醒该等待者自身，幂等）。
    private func cancelWaiter(id: UUID) {
        lock.lock()
        guard let continuation = waiters.removeValue(forKey: id) else {
            lock.unlock()
            return
        }
        lock.unlock()
        continuation.resume(throwing: CancellationError())
    }
}

// MARK: - 受管任务句柄

/// 受管作用域任务句柄：`spawnManagedTask` 的返回值。
/// 可请求协作取消并等待完成；任务错误不外泄（由作用域统一回收）。
public final class ManagedScopeTask: @unchecked Sendable, CustomStringConvertible {
    /// 任务在作用域内的唯一标识（显式指定或自动生成）。
    public let identifier: String

    private let underlying: Task<Void, Never>
    private let record: ScopeTaskRecord

    /// 仅供 `PluginKernel` 内部构造。
    init(identifier: String, record: ScopeTaskRecord, underlying: Task<Void, Never>) {
        self.identifier = identifier
        self.record = record
        self.underlying = underlying
    }

    /// 任务是否已完成。
    public var isFinished: Bool { record.isFinished }

    /// 请求取消任务（协作取消；幂等，不保证立即结束）。
    public func cancel() {
        underlying.cancel()
    }

    /// 等待任务完成；等待者自身被取消时抛 `CancellationError`。
    public func waitForCompletion() async throws {
        try await record.waitForFinish()
    }

    public var description: String {
        "ManagedScopeTask(\(identifier), finished: \(record.isFinished))"
    }
}
