//
// VirtualClock.swift
// MacTool 插件平台 · MacToolPlatformTests · TestKit
//
// 虚拟单调时钟（docs/plugin-development.md 第 10 节）：
// - 以毫秒级虚拟时间推进（advance），绝不读取系统挂钟，也绝不使用
//   真实 Task.sleep；测试内的“时间流逝”只由 advance 驱动；
// - sleep / armSleep：并发任务向时钟注册唤醒，advance 越过截止期时
//   按（截止期, 注册序）确定性唤醒；
// - 两段式 armSleep + token.wait()：先注册后等待，测试可用屏障确认
//   “已注册”再推进，消除注册竞态；waitForArmedSleepers 提供同一
//   保证的单步形式（注册路径主动唤醒，不轮询）；
// - 定时器：注册/取消一次性回调，advance 越过截止期时按序触发；
// - 任务取消时睡眠确定性提前返回（不依赖真实信号量）。
//

import Foundation

/// 虚拟睡眠句柄：`armSleep` 返回的等待凭据。
/// `wait()` 在截止期已过、句柄已取消或任务被取消时立即返回，否则
/// 挂起直到时钟推进越过截止期；一个句柄只允许等待一次。
public final class VirtualSleepToken: @unchecked Sendable {
    /// 截止期（虚拟毫秒）。
    public let deadlineMilliseconds: Int64

    private weak var clock: VirtualClock?

    fileprivate init(clock: VirtualClock, deadlineMilliseconds: Int64) {
        self.clock = clock
        self.deadlineMilliseconds = deadlineMilliseconds
    }

    /// 挂起等待截止期；任务被取消时确定性提前返回（不抛错）。
    public func wait() async {
        await clock?.wait(token: self)
    }

    /// 取消该次睡眠并唤醒等待者（幂等）。
    public func cancel() {
        clock?.cancelSleep(token: self)
    }
}

/// 虚拟定时器句柄：可取消的一次性回调凭据。
public final class VirtualTimerHandle: @unchecked Sendable {
    /// 触发截止期（虚拟毫秒）。
    public let deadlineMilliseconds: Int64
    /// 注册时给定的标识（诊断用）。
    public let identifier: String

    private weak var clock: VirtualClock?
    private let timerID: Int

    fileprivate init(
        clock: VirtualClock, timerID: Int,
        deadlineMilliseconds: Int64, identifier: String
    ) {
        self.clock = clock
        self.timerID = timerID
        self.deadlineMilliseconds = deadlineMilliseconds
        self.identifier = identifier
    }

    /// 取消定时器（幂等）；已触发或已取消的定时器无副作用。
    public func cancel() {
        clock?.cancelTimer(timerID: timerID)
    }

    /// 定时器是否已被取消（或已触发移除）。
    public var isCancelled: Bool {
        clock?.isTimerCancelled(timerID: timerID) ?? true
    }
}

/// 虚拟单调时钟：毫秒级推进、确定性唤醒与定时回调。
/// 全部状态由内部互斥锁保护，可从任意并发域调用。
public final class VirtualClock: @unchecked Sendable, CustomStringConvertible {
    private struct SleeperRecord {
        let token: VirtualSleepToken
        let deadline: Int64
        let sequence: Int
        var continuation: CheckedContinuation<Void, Never>?
        var finished = false
        init(token: VirtualSleepToken, deadline: Int64, sequence: Int) {
            self.token = token
            self.deadline = deadline
            self.sequence = sequence
        }
    }

    private struct TimerRecord {
        let id: Int
        let deadline: Int64
        let sequence: Int
        let identifier: String
        let callback: @Sendable () -> Void
    }

    private struct ArmedWatcher {
        let requiredCount: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private let lock = NSLock()
    private var nowMilliseconds: Int64
    private var sleepers: [SleeperRecord] = []
    private var timers: [TimerRecord] = []
    private var armedWatchers: [ArmedWatcher] = []
    private var sleeperSequence = 0
    private var timerSequence = 0
    private var nextTimerID = 0

    /// 公开构造：虚拟时间从指定毫秒（默认 0）开始。
    public init(startingAtMilliseconds: Int64 = 0) {
        self.nowMilliseconds = startingAtMilliseconds
    }

    // MARK: 读数

    /// 当前虚拟时间（毫秒）。
    public var currentMilliseconds: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return nowMilliseconds
    }

    /// 已注册且尚未唤醒的睡眠者数量。
    public var sleepingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return sleepers.count
    }

    /// 已注册且尚未触发的定时器数量。
    public var scheduledTimerCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return timers.count
    }

    public var description: String {
        lock.lock()
        defer { lock.unlock() }
        return "VirtualClock(\(nowMilliseconds)ms, sleepers: \(sleepers.count), "
            + "timers: \(timers.count))"
    }

    // MARK: 推进

    /// 把虚拟时间推进到指定毫秒并唤醒到期者；返回推进后的当前毫秒。
    /// 单调时钟语义：目标早于当前时间时保持不变（不允许回拨）。
    /// 到期睡眠者按（截止期, 注册序）唤醒，随后按同序触发到期定时器。
    @discardableResult
    public func advance(toMilliseconds target: Int64) -> Int64 {
        lock.lock()
        if target > nowMilliseconds { nowMilliseconds = target }
        let dueSleepers = collectDueSleepersLocked()
        let dueTimers = collectDueTimersLocked()
        let watchers = consumeSatisfiedWatchersLocked()
        lock.unlock()

        for watcher in watchers { watcher.continuation.resume() }
        for sleeper in dueSleepers { sleeper.continuation?.resume() }
        for timer in dueTimers { timer.callback() }
        return currentMilliseconds
    }

    /// 把虚拟时间推进 delta 毫秒并唤醒到期者；返回推进后的当前毫秒。
    @discardableResult
    public func advance(byMilliseconds delta: Int64) -> Int64 {
        advance(toMilliseconds: currentMilliseconds + delta)
    }

    // MARK: 睡眠

    /// 两段式睡眠第一步：注册睡眠并立即返回句柄（不阻塞）。
    /// 截止期不晚于当前时间时视为立即到期（不登记，`wait()` 直接返回）。
    public func armSleep(untilMilliseconds deadline: Int64) -> VirtualSleepToken {
        lock.lock()
        let token = VirtualSleepToken(clock: self, deadlineMilliseconds: deadline)
        if deadline > nowMilliseconds {
            sleeperSequence += 1
            sleepers.append(
                SleeperRecord(token: token, deadline: deadline, sequence: sleeperSequence)
            )
            let watchers = consumeSatisfiedWatchersLocked()
            lock.unlock()
            for watcher in watchers { watcher.continuation.resume() }
        } else {
            lock.unlock()
        }
        return token
    }

    /// 两段式睡眠第一步：注册相对延迟睡眠并立即返回句柄。
    public func armSleep(afterMilliseconds delay: Int64) -> VirtualSleepToken {
        armSleep(untilMilliseconds: currentMilliseconds + delay)
    }

    /// 单段式睡眠：注册并挂起，直到 advance 越过截止期或任务取消。
    /// 绝不使用真实 Task.sleep；等待完全由虚拟时钟驱动。
    public func sleep(milliseconds delay: Int64) async {
        await armSleep(afterMilliseconds: delay).wait()
    }

    /// 确定性等待：直到至少 count 个睡眠者完成注册（已登记未唤醒）。
    /// 由注册路径主动唤醒，不轮询、不依赖真实睡眠。
    public func waitForArmedSleepers(_ count: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if sleepers.count >= count {
                lock.unlock()
                continuation.resume()
                return
            }
            armedWatchers.append(
                ArmedWatcher(requiredCount: count, continuation: continuation)
            )
            lock.unlock()
        }
    }

    // MARK: 定时器

    /// 注册一次性定时回调；返回可取消句柄。
    @discardableResult
    public func scheduleTimer(
        deadlineMilliseconds deadline: Int64,
        identifier: String = "timer",
        callback: @escaping @Sendable () -> Void
    ) -> VirtualTimerHandle {
        lock.lock()
        nextTimerID += 1
        timerSequence += 1
        let record = TimerRecord(
            id: nextTimerID, deadline: deadline, sequence: timerSequence,
            identifier: identifier, callback: callback
        )
        timers.append(record)
        lock.unlock()
        return VirtualTimerHandle(
            clock: self, timerID: nextTimerID,
            deadlineMilliseconds: deadline, identifier: identifier
        )
    }

    /// 注册相对延迟的一次性定时回调。
    @discardableResult
    public func scheduleTimer(
        afterMilliseconds delay: Int64,
        identifier: String = "timer",
        callback: @escaping @Sendable () -> Void
    ) -> VirtualTimerHandle {
        scheduleTimer(
            deadlineMilliseconds: currentMilliseconds + delay,
            identifier: identifier,
            callback: callback
        )
    }

    // MARK: 内部实现

    /// 睡眠等待（token.wait 的时钟侧实现）。
    /// 取消路径：onCancel 同步移除记录并唤醒，等待者确定性返回。
    fileprivate func wait(token: VirtualSleepToken) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                var resumeImmediately = false
                lock.lock()
                if let index = sleepers.firstIndex(where: { $0.token === token }) {
                    if Task.isCancelled {
                        // 任务已取消：移除记录并直接返回。
                        sleepers.remove(at: index)
                        resumeImmediately = true
                    } else {
                        sleepers[index].continuation = continuation
                    }
                } else {
                    // 记录不存在：已被 advance 唤醒或取消移除。
                    resumeImmediately = true
                }
                lock.unlock()
                if resumeImmediately { continuation.resume() }
            }
        } onCancel: {
            token.cancel()
        }
    }

    /// 取消一次睡眠：移除记录并唤醒已挂起的等待者（幂等）。
    fileprivate func cancelSleep(token: VirtualSleepToken) {
        lock.lock()
        guard let index = sleepers.firstIndex(where: { $0.token === token }) else {
            lock.unlock()
            return
        }
        let record = sleepers.remove(at: index)
        lock.unlock()
        record.continuation?.resume()
    }

    fileprivate func cancelTimer(timerID: Int) {
        lock.lock()
        timers.removeAll { $0.id == timerID }
        lock.unlock()
    }

    fileprivate func isTimerCancelled(timerID: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !timers.contains { $0.id == timerID }
    }

    /// 收集到期睡眠者（按截止期与注册序排序）并从注册表移除。
    private func collectDueSleepersLocked() -> [SleeperRecord] {
        var due: [SleeperRecord] = []
        var remaining: [SleeperRecord] = []
        for record in sleepers {
            if record.deadline <= nowMilliseconds {
                var finished = record
                finished.finished = true
                due.append(finished)
            } else {
                remaining.append(record)
            }
        }
        sleepers = remaining
        due.sort { left, right in
            if left.deadline != right.deadline { return left.deadline < right.deadline }
            return left.sequence < right.sequence
        }
        return due
    }

    /// 收集到期定时器（按截止期与注册序排序）并从注册表移除。
    private func collectDueTimersLocked() -> [TimerRecord] {
        var due: [TimerRecord] = []
        var remaining: [TimerRecord] = []
        for record in timers {
            if record.deadline <= nowMilliseconds {
                due.append(record)
            } else {
                remaining.append(record)
            }
        }
        timers = remaining
        due.sort { left, right in
            if left.deadline != right.deadline { return left.deadline < right.deadline }
            return left.sequence < right.sequence
        }
        return due
    }

    /// 消费满足条件的“已注册睡眠者”观察者（调用方持锁）。
    private func consumeSatisfiedWatchersLocked() -> [ArmedWatcher] {
        var resumed: [ArmedWatcher] = []
        var remaining: [ArmedWatcher] = []
        for watcher in armedWatchers {
            if sleepers.count >= watcher.requiredCount {
                resumed.append(watcher)
            } else {
                remaining.append(watcher)
            }
        }
        armedWatchers = remaining
        return resumed
    }
}
