import Foundation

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
