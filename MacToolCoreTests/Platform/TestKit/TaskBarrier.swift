//
// TaskBarrier.swift
// MacTool 插件平台 · MacToolPlatformTests · TestKit
//
// 受控任务屏障（docs/plugin-development.md 第 10 节：取消与超时测试
// 通过测试屏障推进，不依赖实际睡眠）：
// - arrive(at:)：非阻塞登记到达指定命名阶段；
// - arriveAndWait(at:)：登记到达并挂起，直到 release(phase:) 放行；
//   已放行阶段立即返回（迟到的到达不被拦截）；
// - waitForArrivals(count:at:)：测试主线程确定性等待 N 个任务到达，
//   之后再推进时钟或触发取消，消除注册竞态；
// - release / releaseAll / reset：放行与重置；等待可被任务取消
//   确定性唤醒（抛 CancellationError），绝不使用真实睡眠或轮询。
//

import Foundation

/// 受控任务屏障：命名/多阶段到达-放行原语。
/// 全部状态由内部互斥锁保护，可从任意并发域调用。
public final class TaskBarrier: @unchecked Sendable, CustomStringConvertible {
    /// 屏障名称（诊断用）。
    public let name: String

    private struct WaiterRecord {
        let phase: String
        let id: UUID
        var continuation: CheckedContinuation<Void, Error>?
        init(phase: String, id: UUID, continuation: CheckedContinuation<Void, Error>) {
            self.phase = phase
            self.id = id
            self.continuation = continuation
        }
    }

    private struct WatchRecord {
        let phase: String
        let requiredCount: Int
        let id: UUID
        var continuation: CheckedContinuation<Void, Error>?
        init(
            phase: String, requiredCount: Int, id: UUID,
            continuation: CheckedContinuation<Void, Error>
        ) {
            self.phase = phase
            self.requiredCount = requiredCount
            self.id = id
            self.continuation = continuation
        }
    }

    private struct PhaseState {
        var arrivals = 0
        var released = false
    }

    private let lock = NSLock()
    private var phases: [String: PhaseState] = [:]
    private var waiters: [WaiterRecord] = []
    private var watchers: [WatchRecord] = []

    /// 公开构造：可命名屏障以便诊断。
    public init(name: String = "task-barrier") {
        self.name = name
    }

    // MARK: 观测

    /// 阶段到达数（未重置前累计）。
    public func arrivalCount(at phase: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return phases[phase]?.arrivals ?? 0
    }

    /// 阶段是否已被放行。
    public func isReleased(at phase: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return phases[phase]?.released ?? false
    }

    /// 已出现过的阶段名（排序）。
    public var phaseNames: [String] {
        lock.lock()
        defer { lock.unlock() }
        return phases.keys.sorted()
    }

    public var description: String {
        lock.lock()
        defer { lock.unlock() }
        let summary = phases.keys.sorted().map { key in
            let state = phases[key] ?? PhaseState()
            let waiting = waiters.filter { $0.phase == key }.count
            return "\(key)(arrivals: \(state.arrivals), released: \(state.released), "
                + "waiting: \(waiting))"
        }.joined(separator: ", ")
        return "TaskBarrier(\(name): \(summary))"
    }

    // MARK: 到达

    /// 非阻塞登记到达指定阶段；随后唤醒满足条件的到达观察者。
    public func arrive(at phase: String = "default") {
        lock.lock()
        var state = phases[phase] ?? PhaseState()
        state.arrivals += 1
        phases[phase] = state
        let resumed = consumeSatisfiedWatchersLocked()
        lock.unlock()
        for watcher in resumed { watcher.continuation?.resume(returning: ()) }
    }

    /// 登记到达并等待放行；已放行的阶段立即返回。
    /// 任务被取消时抛 `CancellationError`（确定性唤醒）。
    public func arriveAndWait(at phase: String = "default") async throws {
        arrive(at: phase)
        try await waitForRelease(at: phase)
    }

    /// 等待指定阶段被放行；已放行立即返回。
    public func waitForRelease(at phase: String = "default") async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                defer { lock.unlock() }
                if phases[phase]?.released == true {
                    continuation.resume(returning: ())
                    return
                }
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters.append(WaiterRecord(phase: phase, id: waiterID, continuation: continuation))
            }
        } onCancel: { [weak self] in
            self?.cancelWaiter(id: waiterID)
        }
    }

    /// 确定性等待：直到指定阶段到达数达到 count 或该阶段被放行。
    /// 由到达/放行路径主动唤醒，不轮询。
    public func waitForArrivals(_ count: Int, at phase: String = "default") async throws {
        let watcherID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                defer { lock.unlock() }
                let state = phases[phase]
                if (state?.arrivals ?? 0) >= count || state?.released == true {
                    continuation.resume(returning: ())
                    return
                }
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                watchers.append(
                    WatchRecord(
                        phase: phase, requiredCount: count,
                        id: watcherID, continuation: continuation
                    )
                )
            }
        } onCancel: { [weak self] in
            self?.cancelWatcher(id: watcherID)
        }
    }

    // MARK: 放行与重置

    /// 放行指定阶段：唤醒该阶段全部等待者；后续到达立即返回。
    public func release(phase: String = "default") {
        lock.lock()
        var state = phases[phase] ?? PhaseState()
        state.released = true
        let toResume = waiters.filter { $0.phase == phase }
        waiters.removeAll { $0.phase == phase }
        phases[phase] = state
        let watchersToResume = consumeSatisfiedWatchersLocked()
        lock.unlock()

        for waiter in toResume { waiter.continuation?.resume(returning: ()) }
        for watcher in watchersToResume { watcher.continuation?.resume(returning: ()) }
    }

    /// 放行全部已出现的阶段。
    public func releaseAll() {
        lock.lock()
        var toResume: [WaiterRecord] = []
        for key in phases.keys {
            var state = phases[key] ?? PhaseState()
            state.released = true
            toResume.append(contentsOf: waiters.filter { $0.phase == key })
            waiters.removeAll { $0.phase == key }
            phases[key] = state
        }
        let watchersToResume = consumeSatisfiedWatchersLocked()
        lock.unlock()

        for waiter in toResume { waiter.continuation?.resume(returning: ()) }
        for watcher in watchersToResume { watcher.continuation?.resume(returning: ()) }
    }

    /// 重置全部阶段（清空到达计数、放行标记与挂起等待者）。
    /// 挂起中的等待者以 `CancellationError` 唤醒（屏障状态已失效）。
    public func reset() {
        lock.lock()
        let pendingWaiters = waiters
        let pendingWatchers = watchers
        waiters.removeAll()
        watchers.removeAll()
        phases.removeAll()
        lock.unlock()

        for waiter in pendingWaiters {
            waiter.continuation?.resume(throwing: CancellationError())
        }
        for watcher in pendingWatchers {
            watcher.continuation?.resume(throwing: CancellationError())
        }
    }

    // MARK: 内部实现

    /// 取消指定等待者（仅唤醒该等待者自身，幂等）。
    private func cancelWaiter(id: UUID) {
        lock.lock()
        guard let index = waiters.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return
        }
        let waiter = waiters.remove(at: index)
        lock.unlock()
        waiter.continuation?.resume(throwing: CancellationError())
    }

    /// 取消指定观察者（仅唤醒该观察者自身，幂等）。
    private func cancelWatcher(id: UUID) {
        lock.lock()
        guard let index = watchers.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return
        }
        let watcher = watchers.remove(at: index)
        lock.unlock()
        watcher.continuation?.resume(throwing: CancellationError())
    }

    /// 消费满足条件的到达观察者（到达数达标或阶段已放行；调用方持锁）。
    private func consumeSatisfiedWatchersLocked() -> [WatchRecord] {
        var resumed: [WatchRecord] = []
        var remaining: [WatchRecord] = []
        for watcher in watchers {
            let state = phases[watcher.phase]
            let satisfied = (state?.arrivals ?? 0) >= watcher.requiredCount
                || state?.released == true
            if satisfied {
                resumed.append(watcher)
            } else {
                remaining.append(watcher)
            }
        }
        watchers = remaining
        return resumed
    }
}
