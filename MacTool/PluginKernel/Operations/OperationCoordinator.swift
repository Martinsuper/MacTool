//
// OperationCoordinator.swift
// MacTool 插件平台 · PluginKernel 模块 · Operations
//
// 操作与终态协调器（docs/plugin-implementation-tasks.md T11；
// docs/plugin-sdk-protocol.md 第 4、8、9 节）：
// - 注册表管理：start / startChild 创建操作并登记；操作 ID 由宿主
//   任务协调器生成并全局唯一（活跃注册表与已终结记录共同防复用）；
//   操作提交终态后从活跃注册表移除并记入已终结标识记录，取消请求对
//   已终结操作返回 alreadyFinished，仅对未知操作返回 notFound；
// - 父子操作层次：子操作申请预算时总预算绝不重置——
//   childDeadlineMs = min(parentDeadlineMs, nowMs + requestedBudgetMs)，
//   remainingBudgetMs 反映父链最小剩余预算；父操作终结（任何终态）
//   时自动级联收敛全部未终结子操作（含孙代，逐级递归）；
// - 取消：requestCancellation 返回 accepted / alreadyFinished /
//   notFound；accepted 只代表收到取消信号，不是终态；取消确认由
//   操作句柄 acknowledgeCancellation 记录，之后仍由真实结果/期限/
//   断线裁决最终状态；
// - 旧代次失效与作用域绑定：invalidateGeneration 对指定代次的未终结
//   操作提交 staleGeneration 失败终态；handleScopeClose 在作用域关闭
//   时按副作用类别级联取消绑定作用域的未终结操作（供 T12/T14 使用）；
// - 全部状态由内部互斥锁保护；提交回调在锁外执行，避免锁重入；
//   等待一律挂起（不轮询、不使用真实 Task.sleep）。
//

import Foundation
import PluginSDK

// MARK: - 观察者

/// 操作协调器观察者：登记、终态提交、取消确认与迟到回调的记账/诊断
/// 钩子（可对接 T07 TestKit ResourceCounter 或健康统计）。
/// 快照不含正文与密钥；约束：观察者实现不得重入协调器与操作句柄。
public protocol OperationCoordinatorObserver: Sendable {
    /// 操作登记成功。
    func operationDidStart(_ snapshot: OperationSnapshot)
    /// 终态已提交（每个操作至多一次）。
    func operationDidCommitTerminal(_ snapshot: OperationTerminalSnapshot)
    /// 记录取消确认时间戳（非终态）。
    func operationDidAcknowledgeCancellation(_ operationID: OperationID, atMilliseconds: Int64)
    /// 收到取消请求（不代表终态）。
    func operationDidRequestCancellation(_ operationID: OperationID)
    /// 迟到回调被忽略（进入诊断；不覆盖已提交终态）。
    func operationDidDropLateResult(
        _ operationID: OperationID, attemptedStatus: OperationTerminalStatus
    )
}

extension OperationCoordinatorObserver {
    public func operationDidStart(_ snapshot: OperationSnapshot) {}
    public func operationDidCommitTerminal(_ snapshot: OperationTerminalSnapshot) {}
    public func operationDidAcknowledgeCancellation(
        _ operationID: OperationID, atMilliseconds: Int64
    ) {}
    public func operationDidRequestCancellation(_ operationID: OperationID) {}
    public func operationDidDropLateResult(
        _ operationID: OperationID, attemptedStatus: OperationTerminalStatus
    ) {}
}

// MARK: - 协调器

/// 操作与终态协调器：操作注册表、父子层次、取消与终态提交的统一入口。
/// 线程安全（互斥锁保护；提交回调在锁外执行）。
/// 仅供 `PluginKernel` 内部与路由、执行器桥接（T12/T14）及测试使用。
public final class OperationCoordinator:
    ManagedOperationLifecycle, @unchecked Sendable, CustomStringConvertible {
    /// 注入的单调时钟（生产：SystemMonotonicOperationClock；
    /// 测试：虚拟时钟适配器）。
    public let clock: any OperationClock

    private let observer: (any OperationCoordinatorObserver)?
    private var boundScopeRef: ManagedPluginScope?

    private let lock = NSLock()
    /// 活跃（未终结）操作注册表。
    private var operations: [OperationID: ManagedOperationBase] = [:]
    /// 已终结操作标识记录：终态提交后从活跃注册表移除的 ID 记入此处，
    /// 使 requestCancellation 能区分"已终结"（alreadyFinished）与
    /// "未知"（notFound），并防止操作 ID 复用。操作 ID 由宿主生成且
    /// 全局唯一，记录随协调器生命周期存在（回收由 T28 诊断统一处理）。
    private var finishedOperationIDs: Set<OperationID> = []
    /// 父操作 → 子操作索引（子提交终态后由级联路径核销）。
    private var childIndex: [OperationID: [OperationID]] = [:]

    /// 公开构造：注入单调时钟、可选绑定作用域与观察者。
    public init(
        clock: any OperationClock,
        scope: ManagedPluginScope? = nil,
        observer: (any OperationCoordinatorObserver)? = nil
    ) {
        self.clock = clock
        self.boundScopeRef = scope
        self.observer = observer
    }

    // MARK: 诊断

    /// 活跃（未终结）操作数量。
    public var activeOperationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return operations.count
    }

    /// 活跃操作标识（按 rawValue 排序）。
    public func activeOperationIDs() -> [OperationID] {
        lock.lock()
        defer { lock.unlock() }
        return operations.keys.sorted { $0.rawValue < $1.rawValue }
    }

    /// 是否已绑定作用域。
    public var isScopeBound: Bool {
        lock.lock()
        defer { lock.unlock() }
        return boundScopeRef != nil
    }

    public var description: String {
        lock.lock()
        defer { lock.unlock() }
        return "OperationCoordinator(active: \(operations.count), "
            + "children: \(childIndex.count), scopeBound: \(boundScopeRef != nil))"
    }

    // MARK: 操作创建

    /// 创建根操作并登记。申请预算必须在 1...宿主总预算上限
    /// （1 小时）；绝对截止期限 = 当前单调时间 + 申请预算。
    /// 操作 ID 已存在时抛 `PluginError`（kind: invalidState）。
    @discardableResult
    public func start<Output: Sendable>(
        operationID: OperationID,
        pluginID: PluginID,
        generation: GenerationID,
        sideEffectClass: ExecutionSideEffectClass,
        requestedBudgetMilliseconds: Int64
    ) throws -> ManagedOperation<Output> {
        guard requestedBudgetMilliseconds >= 1 else {
            throw PluginError.invalidState("操作申请预算必须 ≥ 1 毫秒")
        }
        guard requestedBudgetMilliseconds <= ProtocolDeadlines.maxTotalBudgetMs else {
            throw PluginError.quotaExceeded(
                "操作申请预算 \(requestedBudgetMilliseconds)ms 超过宿主总预算上限 "
                    + "\(ProtocolDeadlines.maxTotalBudgetMs)ms"
            )
        }
        let nowMs = clock.nowMilliseconds
        return try createOperation(
            operationID: operationID,
            pluginID: pluginID,
            generation: generation,
            sideEffectClass: sideEffectClass,
            parentOperationID: nil,
            deadlineMilliseconds: nowMs + requestedBudgetMilliseconds,
            grantedBudgetMilliseconds: requestedBudgetMilliseconds
        )
    }

    /// 创建子操作并登记（父子操作层次）。
    /// 总预算绝不重置：childDeadlineMs =
    /// min(parentDeadlineMs, nowMs + requestedBudgetMs)，
    /// remainingBudgetMs 反映父链最小剩余预算。
    /// 父操作必须存在且未终结（否则抛 invalidState）；pluginID 与
    /// generation 缺省时继承父操作（跨插件子操作可显式指定）。
    @discardableResult
    public func startChild<Output: Sendable>(
        operationID: OperationID,
        of parentOperationID: OperationID,
        pluginID: PluginID? = nil,
        generation: GenerationID? = nil,
        sideEffectClass: ExecutionSideEffectClass,
        requestedBudgetMilliseconds: Int64
    ) throws -> ManagedOperation<Output> {
        guard requestedBudgetMilliseconds >= 1 else {
            throw PluginError.invalidState("子操作申请预算必须 ≥ 1 毫秒")
        }
        // 父操作核验：必须存在且未终结。
        var parentDeadline: Int64?
        var parentPluginID: PluginID?
        var parentGeneration: GenerationID?
        lock.lock()
        if let parent = operations[parentOperationID] {
            parentDeadline = parent.isTerminal ? nil : parent.deadlineMilliseconds
            parentPluginID = parent.pluginID
            parentGeneration = parent.generation
        }
        lock.unlock()
        guard let parentDeadline, let parentPluginID, let parentGeneration else {
            throw PluginError.invalidState(
                "父操作不存在或已终结，拒绝创建子操作", operationID: parentOperationID
            )
        }
        let nowMs = clock.nowMilliseconds
        let childDeadline = min(parentDeadline, nowMs + requestedBudgetMilliseconds)
        let grantedBudget = max(0, childDeadline - nowMs)
        return try createOperation(
            operationID: operationID,
            pluginID: pluginID ?? parentPluginID,
            generation: generation ?? parentGeneration,
            sideEffectClass: sideEffectClass,
            parentOperationID: parentOperationID,
            deadlineMilliseconds: childDeadline,
            grantedBudgetMilliseconds: grantedBudget
        )
    }

    // MARK: 取消

    /// 请求取消：返回 accepted / alreadyFinished / notFound（第 9 节）。
    /// 活跃操作 → 登记取消信号并返回 accepted（不代表终态）；已提交
    /// 终态的操作（仍在活跃表或已记入已终结记录）→ alreadyFinished；
    /// 未知操作 → notFound。取消确认由操作句柄
    /// `acknowledgeCancellation()` 记录时间戳。
    @discardableResult
    public func requestCancellation(
        operationID: OperationID, reason: String = ""
    ) -> OperationCancelAck {
        lock.lock()
        let operation = operations[operationID]
        let isFinished = finishedOperationIDs.contains(operationID)
        lock.unlock()
        if let operation {
            if operation.isTerminal { return .alreadyFinished }
            operation.requestCancellationSignal()
            return .accepted
        }
        // 活跃表中已不存在：已终结操作返回 alreadyFinished，
        // 仅未知操作返回 notFound。
        return isFinished ? .alreadyFinished : .notFound
    }

    // MARK: 旧代次失效与作用域绑定

    /// 旧代次失效：对指定代次的全部未终结操作提交 staleGeneration 失败
    /// 终态（第 13 节：代次更新使全部旧回调和旧能力失效）；返回收敛的
    /// 操作数量。已终结操作不受影响，其迟到回调仍被忽略。
    @discardableResult
    public func invalidateGeneration(
        _ generation: GenerationID, reason: String = "代次已失效"
    ) -> Int {
        let targets: [ManagedOperationBase]
        lock.lock()
        targets = operations.values.filter { $0.generation == generation }
        lock.unlock()
        for target in targets {
            target.invalidateAsStaleGeneration(reason: reason)
        }
        return targets.count
    }

    /// 绑定作用域：登记后启动的操作随作用域关闭统一收敛
    /// （供 T12/T14 使用）。重复绑定同一作用域幂等；绑定不同作用域抛
    /// `PluginError`（kind: invalidState）。
    public func bind(scope: ManagedPluginScope) throws {
        lock.lock()
        defer { lock.unlock() }
        if let bound = boundScopeRef, bound !== scope {
            throw PluginError.invalidState("协调器已绑定其他作用域，拒绝重复绑定")
        }
        boundScopeRef = scope
    }

    /// 作用域关闭：按副作用类别级联取消该作用域下全部未终结操作
    /// （可重算类别 → cancelled；非幂等写入 → outcomeUnknown）；
    /// 返回收敛的操作数量。作用域未绑定时返回 0（幂等）。
    /// `report` 供调用方传递关闭报告（残留诊断由 T12/T14 处理）。
    @discardableResult
    public func handleScopeClose(
        from scope: ManagedPluginScope, report: ScopeCloseReport
    ) -> Int {
        let targets: [ManagedOperationBase]
        lock.lock()
        let isBound = boundScopeRef.map { $0 === scope } ?? false
        targets = isBound
            ? operations.values.filter { !$0.isTerminal }
            : []
        lock.unlock()
        for target in targets {
            target.cascadeCancelFromParent(reason: "作用域已关闭")
        }
        return targets.count
    }

    // MARK: 内部实现

    /// 创建操作句柄并登记（登记先于期限调度，避免期限竞态登记泄漏）。
    /// 操作 ID 不得与活跃操作或已终结操作记录复用。
    private func createOperation<Output: Sendable>(
        operationID: OperationID,
        pluginID: PluginID,
        generation: GenerationID,
        sideEffectClass: ExecutionSideEffectClass,
        parentOperationID: OperationID?,
        deadlineMilliseconds: Int64,
        grantedBudgetMilliseconds: Int64
    ) throws -> ManagedOperation<Output> {
        // 快速失败：ID 已在用（活跃或已终结）时先拒绝，避免构造孤儿句柄。
        lock.lock()
        let alreadyInUse = operations[operationID] != nil
            || finishedOperationIDs.contains(operationID)
        lock.unlock()
        if alreadyInUse {
            throw PluginError.invalidState("操作 ID 已存在：\(operationID.rawValue)")
        }
        let operation = ManagedOperation<Output>(
            operationID: operationID,
            pluginID: pluginID,
            generation: generation,
            sideEffectClass: sideEffectClass,
            parentOperationID: parentOperationID,
            deadlineMilliseconds: deadlineMilliseconds,
            grantedBudgetMilliseconds: grantedBudgetMilliseconds,
            clock: clock,
            lifecycle: self
        )
        lock.lock()
        if operations[operationID] != nil || finishedOperationIDs.contains(operationID) {
            lock.unlock()
            throw PluginError.invalidState("操作 ID 已存在：\(operationID.rawValue)")
        }
        operations[operationID] = operation
        if let parentOperationID {
            childIndex[parentOperationID, default: []].append(operationID)
        }
        lock.unlock()

        // 截止期限已过：句柄构造时即已提交超时终态（提交发生在登记
        // 之前），此处记入已终结记录、从注册表移除并跳过登记通知。
        if operation.isTerminal {
            lock.lock()
            finishedOperationIDs.insert(operationID)
            operations.removeValue(forKey: operationID)
            lock.unlock()
        } else {
            observer?.operationDidStart(snapshot(for: operation))
        }
        return operation
    }

    /// 登记快照。
    private func snapshot(for operation: ManagedOperationBase) -> OperationSnapshot {
        OperationSnapshot(
            operationID: operation.operationID,
            pluginID: operation.pluginID,
            generation: operation.generation,
            parentOperationID: operation.parentOperationID,
            sideEffectClass: operation.sideEffectClass,
            deadlineMilliseconds: operation.deadlineMilliseconds,
            grantedBudgetMilliseconds: operation.grantedBudgetMilliseconds
        )
    }

    /// 终态快照（提交后调用；终态必然存在）。
    private func terminalSnapshot(
        for operation: ManagedOperationBase
    ) -> OperationTerminalSnapshot {
        OperationTerminalSnapshot(
            operationID: operation.operationID,
            status: operation.terminalStatus ?? .failed,
            error: operation.terminalError
        )
    }
}

// MARK: - 生命周期回调（ManagedOperationLifecycle）

extension OperationCoordinator {
    /// 终态已提交：记入已终结标识记录（取消请求据此返回
    /// alreadyFinished），从活跃注册表移除，级联收敛全部未终结子操作
    /// （逐级递归），并通知观察者。锁外执行（commit 在自身锁外调用
    /// 本方法）。
    func operationDidCommitTerminal(_ operation: ManagedOperationBase) {
        var cascadeTargets: [ManagedOperationBase] = []
        lock.lock()
        finishedOperationIDs.insert(operation.operationID)
        operations.removeValue(forKey: operation.operationID)
        let childIDs = childIndex.removeValue(forKey: operation.operationID) ?? []
        cascadeTargets = childIDs.compactMap { operations[$0] }
        lock.unlock()

        let snapshot = terminalSnapshot(for: operation)
        for child in cascadeTargets {
            child.cascadeCancelFromParent(
                reason: "父操作已进入终态(\(snapshot.status.rawValue))"
            )
        }
        observer?.operationDidCommitTerminal(snapshot)
    }

    /// 取消确认时间戳（非终态；仅观察者通知）。
    func operationDidAcknowledgeCancellation(
        _ operation: ManagedOperationBase, atMilliseconds: Int64
    ) {
        observer?.operationDidAcknowledgeCancellation(
            operation.operationID, atMilliseconds: atMilliseconds
        )
    }

    /// 取消请求登记（不代表终态；仅观察者通知）。
    func operationDidRequestCancellation(_ operation: ManagedOperationBase) {
        observer?.operationDidRequestCancellation(operation.operationID)
    }

    /// 迟到回调被忽略：进入诊断，不覆盖已提交终态。
    func operationDidDropLateResult(
        _ operation: ManagedOperationBase, attemptedStatus: OperationTerminalStatus
    ) {
        observer?.operationDidDropLateResult(
            operation.operationID, attemptedStatus: attemptedStatus
        )
    }
}
