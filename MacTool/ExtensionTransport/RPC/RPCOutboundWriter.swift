//
// RPCOutboundWriter.swift
// MacTool 插件平台 · ExtensionTransport 模块 · RPC
//
// 串行出站帧写入器（docs/plugin-sdk-protocol.md 第 6、13 节）：
// - enqueue 为同步接口：调用方（通道 actor）在注册待响应表的同一同步
//   段内提交帧，保证"先登记、后出帧"，响应不可能先于登记到达；
// - 内部泵任务逐帧交付 sink，一次一帧、绝不交错；控制帧优先于业务帧
//   排水（控制预留槽位的出站侧）：业务帧排队/被门闸阻塞时，控制帧
//   仍然先出；
// - 两条车道各自有界：队列满时以结构化配额错误拒绝提交方，绝不无界
//   堆积；
// - sink 抛错（写端故障）时毒化写入器：丢弃排队帧并上报通道统一断开；
// - close(reason:) 丢弃排队帧并拒绝后续提交（断线统一关闭读写管线）。
//

import Foundation

/// 串行出站帧写入器（锁保护，enqueue 可从同步上下文直接调用）。
public final class RPCOutboundWriter: @unchecked Sendable {
    /// 同步帧 sink：每次完整帧以单次调用交付（如 transport.write）。
    public typealias Sink = @Sendable (Data) async throws -> Void

    private let lock = NSLock()
    private let sink: Sink
    private let onWriteFailure: @Sendable () -> Void
    private let businessQueueLimit: Int
    private let controlQueueLimit: Int

    private var controlQueue: [Data] = []
    private var businessQueue: [Data] = []
    private var isPumping = false
    private var failure: RPCChannelError?

    /// 公开构造：两条车道的队列上限必须为正数。
    public init(
        businessQueueLimit: Int,
        controlQueueLimit: Int,
        sink: @escaping Sink,
        onWriteFailure: @escaping @Sendable () -> Void
    ) throws {
        guard businessQueueLimit >= 1 else {
            throw RPCLimitsError.nonPositive(field: "businessQueueLimit")
        }
        guard controlQueueLimit >= 1 else {
            throw RPCLimitsError.nonPositive(field: "controlQueueLimit")
        }
        self.businessQueueLimit = businessQueueLimit
        self.controlQueueLimit = controlQueueLimit
        self.sink = sink
        self.onWriteFailure = onWriteFailure
    }

    // MARK: 提交

    /// 同步提交一帧（控制优先的排水由泵任务完成）。
    /// 队列已满以结构化配额错误拒绝；已毒化/关闭以断线错误拒绝。
    public func enqueue(_ frame: Data, lane: RPCLane) throws {
        lock.lock()
        defer { lock.unlock() }
        if let failure { throw failure }
        switch lane {
        case .control:
            guard controlQueue.count < controlQueueLimit else {
                throw RPCChannelError.quotaExceeded(
                    .outboundControlQueueFull(limit: controlQueueLimit)
                )
            }
            controlQueue.append(frame)
        case .business:
            guard businessQueue.count < businessQueueLimit else {
                throw RPCChannelError.quotaExceeded(
                    .outboundBusinessQueueFull(limit: businessQueueLimit)
                )
            }
            businessQueue.append(frame)
        }
        startPumpLocked()
    }

    // MARK: 关闭与观测

    /// 关闭写入器：丢弃排队帧并拒绝后续提交（幂等；保留先前的故障原因）。
    public func close(reason: RPCChannelError = .closed(.closedLocally)) {
        lock.lock()
        defer { lock.unlock() }
        if failure == nil { failure = reason }
        controlQueue.removeAll()
        businessQueue.removeAll()
    }

    /// 是否已毒化（写端故障或已关闭）。
    public var hasFailed: Bool {
        lock.lock(); defer { lock.unlock() }
        return failure != nil
    }

    /// 排队帧数（control, business；诊断/测试）。
    public var queuedFrameCounts: (control: Int, business: Int) {
        lock.lock(); defer { lock.unlock() }
        return (controlQueue.count, businessQueue.count)
    }

    // MARK: 泵

    private func startPumpLocked() {
        guard !isPumping else { return }
        isPumping = true
        Task.detached { [self] in
            await pumpLoop()
        }
    }

    /// 泵循环取帧动作：空/故障 → 停止；否则交付一帧（控制优先）。
    /// 「取空并关闸」与「入队并开泵」都在同一段锁内完成，无交错窗口。
    private enum PumpAction {
        case stop
        case deliver(Data)
    }

    private func nextPumpActionLocked() -> PumpAction {
        lock.withLock {
            if failure != nil {
                isPumping = false
                return .stop
            }
            if controlQueue.isEmpty && businessQueue.isEmpty {
                isPumping = false
                return .stop
            }
            let frame = !controlQueue.isEmpty
                ? controlQueue.removeFirst()
                : businessQueue.removeFirst()
            return .deliver(frame)
        }
    }

    private func pumpLoop() async {
        while true {
            switch nextPumpActionLocked() {
            case .stop:
                return
            case .deliver(let frame):
                do {
                    try await sink(frame)
                } catch {
                    lock.withLock {
                        failure = .closed(.writeFailure)
                        controlQueue.removeAll()
                        businessQueue.removeAll()
                        isPumping = false
                    }
                    onWriteFailure()
                    return
                }
            }
        }
    }
}
