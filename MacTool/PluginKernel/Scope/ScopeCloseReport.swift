//
// ScopeCloseReport.swift
// MacTool 插件平台 · PluginKernel 模块 · Scope
//
// 作用域关闭报告与可注入清理期限（docs/plugin-implementation-tasks.md
// T09；docs/plugin-sdk-protocol.md 第 4、8.1 节；docs/plugin-development.md
// 第 6 节）：
// - ScopeCloseReport：releasedCount、residuals 与 isClean；residuals
//   非空表示存在未回收资源，宿主不得重新使用该实例（第 8.1 节）；
// - ScopeCleanupDeadline：可注入的清理期限；期限调度由调用方提供
//   （生产环境使用真实单调时钟，测试注入虚拟时钟），内核自身绝不
//   使用真实睡眠或轮询；
// - ManagedScopeReclaimObserver：回收观察者钩子，按令牌类别与标识
//   通知记账设施（T07 TestKit ResourceCounter）或其他诊断钩子。
//

import PluginSDK

// MARK: - 关闭报告

/// 作用域关闭报告：成功回收数量与未回收资源摘要。
/// 残留摘要仅列资源种类与数量（与 `ResourceResidualSummary` 一致），
/// 非空时宿主不得重新使用该实例。
public struct ScopeCloseReport: Sendable, Equatable, CustomStringConvertible {
    /// 成功回收的资源数量：释放成功的令牌（含无释放器的直接核销）
    /// 加上关闭时收敛的子任务数量。
    public let releasedCount: Int
    /// 未回收资源摘要（按类别聚合，非空即不干净）。
    public let residuals: [ResourceResidualSummary]

    /// 是否无任何残留。
    public var isClean: Bool { residuals.isEmpty }

    /// 公开构造。
    public init(releasedCount: Int, residuals: [ResourceResidualSummary]) {
        self.releasedCount = releasedCount
        self.residuals = residuals
    }

    /// 相等语义：releasedCount 与 residuals 的 kind/count 全等
    /// （便于测试断言幂等 close 返回同一份报告）。
    public static func == (lhs: ScopeCloseReport, rhs: ScopeCloseReport) -> Bool {
        guard lhs.releasedCount == rhs.releasedCount,
            lhs.residuals.count == rhs.residuals.count else {
            return false
        }
        for (left, right) in zip(lhs.residuals, rhs.residuals) {
            if left.kind != right.kind || left.count != right.count {
                return false
            }
        }
        return true
    }

    public var description: String {
        let residualText = residuals.isEmpty
            ? "无"
            : residuals.map { "\($0.kind)×\($0.count)" }.joined(separator: ", ")
        return "ScopeCloseReport(released: \(releasedCount), residuals: \(residualText))"
    }

    /// 按类别聚合残留数量并构造结构化摘要。
    /// 输出顺序：`ScopeTokenKind` 枚举序在前，其余类别按名称排序。
    /// 受控类别名与数量均满足摘要校验（种类 ≤ 64 码点、数量 ≥ 1），
    /// 校验失败属于不可达分支，防御性跳过且不中断回收流程。
    static func summarize(_ counts: [String: Int64]) -> [ResourceResidualSummary] {
        var orderedKinds = ScopeTokenKind.allCases.map(\.rawValue)
        orderedKinds.append(
            contentsOf: counts.keys.filter { !orderedKinds.contains($0) }.sorted()
        )
        var summaries: [ResourceResidualSummary] = []
        for kind in orderedKinds {
            guard let count = counts[kind], count > 0 else { continue }
            do {
                summaries.append(
                    try ResourceResidualSummary(
                        json: .object([
                            "kind": .string(kind),
                            "count": .number(.int(count))
                        ]),
                        path: .root
                    )
                )
            } catch {
                continue
            }
        }
        return summaries
    }
}

// MARK: - 可注入清理期限

/// 期限触发句柄：可取消的一次性期限凭据。
public protocol ScopeDeadlineHandle: Sendable {
    /// 取消期限触发（幂等）；已触发或已取消的句柄无副作用。
    func cancel()
}

/// 可注入的清理期限：内核在等待子任务收敛与执行释放器时使用。
/// 期限调度由注入方提供（生产环境使用真实单调时钟，测试注入虚拟
/// 时钟与屏障实现确定性推进）；内核自身不使用真实睡眠或轮询。
public struct ScopeCleanupDeadline: Sendable {
    /// 期限时长（毫秒，非负）。
    public let milliseconds: Int64
    /// 注册一次性期限触发回调；返回句柄用于取消。
    /// `label` 标识本次期限用途（如任务收敛、单个释放器），供观察与
    /// 诊断；`fire` 到期时被调用，重复触发由内核幂等处理。
    public let schedule: @Sendable (
        _ delayMilliseconds: Int64,
        _ label: String,
        _ fire: @escaping @Sendable () -> Void
    ) -> any ScopeDeadlineHandle

    /// 公开构造；负数时长按 0 处理（立即到期语义由调度方表达）。
    public init(
        milliseconds: Int64,
        schedule: @escaping @Sendable (
            _ delayMilliseconds: Int64,
            _ label: String,
            _ fire: @escaping @Sendable () -> Void
        ) -> any ScopeDeadlineHandle
    ) {
        self.milliseconds = max(0, milliseconds)
        self.schedule = schedule
    }
}

// MARK: - 回收观察者

/// 作用域回收观察者：按令牌类别与任务标识通知记账/诊断钩子，
/// 方便与 T07 TestKit 的 `ResourceCounter` 联调或接入其他健康统计。
/// 全部方法为异步；默认实现为空，观察者按需覆盖。
/// 约束：观察者实现不得在通知内重入调用作用域方法（登记/关闭等），
/// 以免与回收路径形成相互等待；通知只做自身状态记账。
public protocol ManagedScopeReclaimObserver: Sendable {
    /// 令牌登记成功。
    func scopeDidTrackToken(_ token: ScopeTrackedToken) async
    /// 令牌释放成功（含无释放器令牌在关闭时的直接核销）。
    func scopeDidReleaseToken(_ token: ScopeTrackedToken) async
    /// 令牌释放失败，计入残留（记账保持不释放）。
    func scopeDidResidualToken(_ token: ScopeTrackedToken) async
    /// 子任务登记（identifier 为作用域内唯一标识）。
    func scopeDidSpawnTask(identifier: String?) async
    /// 子任务收敛；timedOut 为 true 表示关闭期限到达仍未收敛（残留），
    /// 该任务此后若自行完成仍会以 timedOut 为 false 再次通知。
    func scopeDidFinishTask(identifier: String?, timedOut: Bool) async
}

extension ManagedScopeReclaimObserver {
    public func scopeDidTrackToken(_ token: ScopeTrackedToken) async {}
    public func scopeDidReleaseToken(_ token: ScopeTrackedToken) async {}
    public func scopeDidResidualToken(_ token: ScopeTrackedToken) async {}
    public func scopeDidSpawnTask(identifier: String?) async {}
    public func scopeDidFinishTask(identifier: String?, timedOut: Bool) async {}
}
