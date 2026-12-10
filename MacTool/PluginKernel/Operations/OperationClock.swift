//
// OperationClock.swift
// MacTool 插件平台 · PluginKernel 模块 · Operations
//
// 操作单调时钟与可注入调度器（docs/plugin-implementation-tasks.md T11；
// docs/plugin-sdk-protocol.md 第 2.1、4、8 节）：
// - 执行期限在 SDK 使用单调时钟，跨进程只发送剩余毫秒预算；宿主原始
//   计时器始终是最终上限（第 2.1、8 节）；
// - OperationClock：可注入的单调时钟协议——读取当前毫秒与注册一次性
//   期限回调。生产环境使用 SystemMonotonicOperationClock（真实单调
//   时间 + Dispatch 定时器）；测试注入 T07 VirtualClock 的适配器，
//   时间推进完全由 advance 驱动；
// - 内核自身绝不使用真实 Task.sleep 或轮询：一切"等待"均为两段式
//   登记后的挂起，期限触发由注入的调度器回调。
//

import Foundation
import PluginSDK

// MARK: - 期限句柄

/// 期限触发句柄：可取消的一次性期限凭据（与 `ScopeDeadlineHandle`
/// 同语义）；已触发或已取消的句柄再取消无副作用。
public protocol OperationDeadlineHandle: Sendable {
    /// 取消期限触发（幂等）。
    func cancel()
}

// MARK: - 单调时钟协议

/// 操作单调时钟：读取当前毫秒并注册一次性期限回调。
/// 时钟读数必须单调不减（同一时钟帧内）；`deadlineMilliseconds` 以
/// 本时钟自身的读数为参照（绝对单调截止期限）。
/// 内核绝不使用真实 `Task.sleep` 或轮询；等待由期限回调或显式提交
/// 驱动。
public protocol OperationClock: Sendable {
    /// 当前单调时间（毫秒）。
    var nowMilliseconds: Int64 { get }

    /// 注册一次性期限回调；返回句柄用于取消。
    /// `identifier` 标识本次期限用途（如操作 ID），供观察与诊断。
    /// `fire` 到期时被调用；重复触发由内核幂等处理（终态只提交一次）。
    func scheduleDeadline(
        deadlineMilliseconds: Int64,
        identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle
}

// MARK: - 生产实现

/// 生产单调时钟：以 `DispatchTime`（系统单调时间）为读数，
/// 以 `DispatchSourceTimer` 注册一次性期限回调。仅用于生产环境；
/// 测试必须注入虚拟时钟，避免真实时间流逝引入不确定性。
public final class SystemMonotonicOperationClock:
    OperationClock, @unchecked Sendable, CustomStringConvertible {
    /// 公开构造。
    public init() {}

    /// 当前系统单调时间（毫秒；自系统启动起计，单调不减）。
    public var nowMilliseconds: Int64 {
        let nanoseconds = DispatchTime.now().uptimeNanoseconds
        return Int64(nanoseconds / 1_000_000)
    }

    /// 注册一次性期限回调；延迟为期限与当前读数的差值（负数按 0 处理，
    /// 由调度方立即到期语义表达）。
    public func scheduleDeadline(
        deadlineMilliseconds: Int64,
        identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        let delayMilliseconds = max(0, deadlineMilliseconds - nowMilliseconds)
        let source = DispatchSource.makeTimerSource(
            queue: DispatchQueue.global(qos: .utility)
        )
        source.schedule(
            deadline: .now() + .milliseconds(Int(clamping: delayMilliseconds))
        )
        source.setEventHandler(handler: fire)
        source.resume()
        return SystemDeadlineHandle(source: source)
    }

    public var description: String {
        "SystemMonotonicOperationClock(\(nowMilliseconds)ms)"
    }
}

/// `DispatchSourceTimer` 的期限句柄包装。
final class SystemDeadlineHandle: OperationDeadlineHandle, @unchecked Sendable {
    private let source: DispatchSourceTimer

    init(source: DispatchSourceTimer) {
        self.source = source
    }

    func cancel() {
        source.cancel()
    }
}
