//
// ManagedOperation.swift
// MacTool 插件平台 · PluginKernel 模块 · Operations
//
// 操作句柄与单一终态提交（docs/plugin-implementation-tasks.md T11；
// docs/plugin-sdk-protocol.md 第 4、8、9 节）：
// - 跟踪字段：OperationID、PluginID、运行代次、执行副作用分类、可选
//   父操作、绝对单调截止期限与剩余预算（预算只读，不能自行延长）；
// - 单一终态提交（Race-Free Single Terminal Commit）：成功（complete）、
//   错误失败（fail）、显式取消（cancel）、期限超时（expireDeadline）、
//   断线/崩溃通知（disconnect）竞争时只提交一次终态；先到者胜出，
//   后续迟到回调一律忽略且绝不覆盖或污染已提交终态；
// - 取消确认不是终态：acknowledgeCancellation() 仅记录收到取消确认的
//   时间戳/标记，不提交终态、不伪造成功/失败完成；之后仍由真实结果、
//   期限或断线裁决最终状态（第 9 节：成功已提交后收到取消仍保留成功）；
// - result() 等待唯一终态：等待者可被自身任务取消确定性唤醒
//   （绝不使用真实 Task.sleep 或轮询）；
// - 全部状态由内部互斥锁保护，提交与等待无锁内回调，可从任意并发域
//   调用。
//

import Foundation
import PluginSDK

// MARK: - 注册表内部接口（非泛型擦除）

/// 操作句柄的非泛型注册接口：协调器注册表与级联/观察路径使用，
/// 不暴露类型化输出。
protocol ManagedOperationBase: AnyObject, Sendable {
    /// 操作标识。
    var operationID: OperationID { get }
    /// 插件命名空间 ID。
    var pluginID: PluginID { get }
    /// 运行代次。
    var generation: GenerationID { get }
    /// 可选父操作标识。
    var parentOperationID: OperationID? { get }
    /// 执行副作用分类。
    var sideEffectClass: ExecutionSideEffectClass { get }
    /// 绝对单调截止期限（毫秒）。
    var deadlineMilliseconds: Int64 { get }
    /// 创建时生效的预算毫秒（子操作已被父期限裁剪）。
    var grantedBudgetMilliseconds: Int64 { get }
    /// 是否已提交终态。
    var isTerminal: Bool { get }
    /// 已提交的终态类别；未提交返回 nil。
    var terminalStatus: OperationTerminalStatus? { get }
    /// 失败类终态的错误；未提交或成功终态返回 nil。
    var terminalError: PluginError? { get }

    /// 父操作终结/作用域关闭时的级联取消（终态裁决按副作用类别）。
    func cascadeCancelFromParent(reason: String)

    /// 旧代次失效：提交 staleGeneration 失败终态。
    func invalidateAsStaleGeneration(reason: String)

    /// 登记取消请求（不代表终态；协调器 requestCancellation 路径）。
    func requestCancellationSignal()
}

// MARK: - 生命周期回调（协调器实现）

/// 操作句柄到协调器的生命周期回调（internal；协调器负责登记表维护、
/// 级联与观察者分发）。回调不得重入操作句柄的提交路径。
protocol ManagedOperationLifecycle: AnyObject, Sendable {
    /// 终态已提交（协调器从注册表移除并级联未终结子操作）。
    func operationDidCommitTerminal(_ operation: ManagedOperationBase)
    /// 记录取消确认时间戳（非终态）。
    func operationDidAcknowledgeCancellation(
        _ operation: ManagedOperationBase, atMilliseconds: Int64
    )
    /// 收到取消请求（执行器据此停止工作；不代表终态）。
    func operationDidRequestCancellation(_ operation: ManagedOperationBase)
    /// 迟到回调被忽略（进入诊断；不覆盖已提交终态）。
    func operationDidDropLateResult(
        _ operation: ManagedOperationBase, attemptedStatus: OperationTerminalStatus
    )
}

// MARK: - 操作句柄

/// 受管操作句柄：一次业务调用的期限、取消与唯一终态。
/// 泛型参数 `Output` 为该操作的类型化输出（提交前由路由层按
/// outputSchema 校验，T12）。
public final class ManagedOperation<Output: Sendable>:
    ManagedOperationBase, @unchecked Sendable, CustomStringConvertible {
    // MARK: 跟踪字段

    /// 操作标识（宿主任务协调器生成）。
    public let operationID: OperationID
    /// 插件命名空间 ID。
    public let pluginID: PluginID
    /// 运行代次（每次激活唯一）。
    public let generation: GenerationID
    /// 执行副作用分类（断线/超时/级联终态裁决依据）。
    public let sideEffectClass: ExecutionSideEffectClass
    /// 可选父操作标识（子操作由内核核验归属）。
    public let parentOperationID: OperationID?
    /// 绝对单调截止期限（毫秒；OperationClock 时钟帧内）。
    /// 子操作截止期限 = min(父操作截止期限, 当前时间 + 申请预算)，
    /// 总预算绝不重置；remainingBudgetMs 反映父链最小剩余预算。
    public let deadlineMilliseconds: Int64
    /// 创建时生效的预算毫秒（根操作为申请值；子操作为裁剪后值）。
    public let grantedBudgetMilliseconds: Int64

    // MARK: 内部状态

    private let clock: any OperationClock
    private weak var lifecycle: (any ManagedOperationLifecycle)?

    private let lock = NSLock()
    private var terminalOutcome: OperationTerminalOutcome<Output>?
    private var waiters: [UUID: CheckedContinuation<OperationTerminalOutcome<Output>, Error>] = [:]
    private var cancellationRequestedFlag = false
    private var cancellationAcknowledgedAtMs: Int64?
    /// 期限句柄：构造时注册；可选 var（默认 nil）以满足初始化器内
    /// 捕获 self 的确定性初始化要求。
    private var deadlineHandle: (any OperationDeadlineHandle)?

    /// 仅供 `OperationCoordinator` 构造。
    init(
        operationID: OperationID,
        pluginID: PluginID,
        generation: GenerationID,
        sideEffectClass: ExecutionSideEffectClass,
        parentOperationID: OperationID?,
        deadlineMilliseconds: Int64,
        grantedBudgetMilliseconds: Int64,
        clock: any OperationClock,
        lifecycle: any ManagedOperationLifecycle
    ) {
        self.operationID = operationID
        self.pluginID = pluginID
        self.generation = generation
        self.sideEffectClass = sideEffectClass
        self.parentOperationID = parentOperationID
        self.deadlineMilliseconds = deadlineMilliseconds
        self.grantedBudgetMilliseconds = grantedBudgetMilliseconds
        self.clock = clock
        self.lifecycle = lifecycle
        // 截止期限已过：立即按副作用类别提交超时终态（不依赖后续调度
        // 触发）；未过：注册一次性期限回调，到期触发 expireDeadline。
        if deadlineMilliseconds <= clock.nowMilliseconds {
            let error = OperationTerminalAdjudication.deadlineExpiredError(
                sideEffectClass: sideEffectClass, operationID: operationID
            )
            if sideEffectClass.isOutcomeUnknownOnInterruption {
                commit(.outcomeUnknown(error))
            } else {
                commit(.expiredDeadline(error))
            }
        } else {
            deadlineHandle = clock.scheduleDeadline(
                deadlineMilliseconds: deadlineMilliseconds,
                identifier: "operation-\(operationID.rawValue)"
            ) { [weak self] in
                self?.expireDeadline()
            }
        }
    }

    // MARK: 查询

    /// 剩余毫秒预算（绝对截止期限与当前单调时间的差值；
    /// 只读：不能自行延长预算，子操作反映父链最小剩余预算）。
    public var remainingBudgetMilliseconds: Int64 {
        max(0, deadlineMilliseconds - clock.nowMilliseconds)
    }

    /// 是否已提交终态。
    public var isTerminal: Bool {
        lock.lock()
        defer { lock.unlock() }
        return terminalOutcome != nil
    }

    /// 已提交的终态类别；未提交返回 nil。
    public var terminalStatus: OperationTerminalStatus? {
        lock.lock()
        defer { lock.unlock() }
        return terminalOutcome?.status
    }

    /// 失败类终态的错误；未提交或成功终态返回 nil。
    public var terminalError: PluginError? {
        lock.lock()
        defer { lock.unlock() }
        return terminalOutcome?.error
    }

    /// 是否已收到取消请求（不代表终态）。
    public var isCancellationRequested: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancellationRequestedFlag
    }

    /// 取消确认时间戳（单调毫秒）；未确认返回 nil。
    /// 取消确认不是终态：仅记录收到取消确认的时间标记。
    public var cancellationAcknowledgedAtMilliseconds: Int64? {
        lock.lock()
        defer { lock.unlock() }
        return cancellationAcknowledgedAtMs
    }

    public var description: String {
        lock.lock()
        let status = terminalOutcome.map { "\($0.status.rawValue)" } ?? "活跃"
        let acknowledged = cancellationAcknowledgedAtMs.map { "，确认@\($0)ms" } ?? ""
        lock.unlock()
        return "ManagedOperation(\(operationID.rawValue), \(pluginID.rawValue)"
            + "@\(generation.rawValue), \(sideEffectClass.rawValue), "
            + "deadline: \(deadlineMilliseconds)ms, \(status)\(acknowledged))"
    }

    // MARK: 终态提交入口（先到者胜出）

    /// 提交成功结果；已提交终态时返回 false（迟到结果被忽略）。
    @discardableResult
    public func complete(_ output: Output) -> Bool {
        commit(.succeeded(output))
    }

    /// 提交错误失败终态；已提交终态时返回 false。
    @discardableResult
    public func fail(_ error: PluginError) -> Bool {
        commit(.failed(error))
    }

    /// 提交显式取消终态（宿主断言未发生副作用或纯计算已停止）；
    /// 已提交终态时返回 false。
    @discardableResult
    public func cancel(reason: String) -> Bool {
        commit(.cancelled(OperationTerminalAdjudication.cancelledError(
            reason: reason, sideEffectClass: sideEffectClass, operationID: operationID
        )))
    }

    /// 提交期限超时终态（期限调度器触发或宿主显式调用）；
    /// 按副作用类别裁决：nonIdempotentWrite → outcomeUnknown，
    /// readOnly/idempotentWrite → expiredDeadline（可重算）。
    /// 已提交终态时返回 false。
    @discardableResult
    public func expireDeadline() -> Bool {
        let error = OperationTerminalAdjudication.deadlineExpiredError(
            sideEffectClass: sideEffectClass, operationID: operationID
        )
        if sideEffectClass.isOutcomeUnknownOnInterruption {
            return commit(.outcomeUnknown(error))
        }
        return commit(.expiredDeadline(error))
    }

    /// 提交断线/崩溃通知终态；按副作用类别裁决：
    /// nonIdempotentWrite → outcomeUnknown（结果未知，禁止自动重试），
    /// readOnly/idempotentWrite → failed（dependencyUnavailable，可重算）。
    /// 已提交终态时返回 false。
    @discardableResult
    public func disconnect(reason: String) -> Bool {
        let error = OperationTerminalAdjudication.disconnectedError(
            reason: reason, sideEffectClass: sideEffectClass, operationID: operationID
        )
        if sideEffectClass.isOutcomeUnknownOnInterruption {
            return commit(.outcomeUnknown(error))
        }
        return commit(.failed(error))
    }

    /// 记录取消确认：仅记录收到取消确认的时间戳/标记，不提交终态、
    /// 不伪造成功/失败完成；之后仍由真实结果/期限/断线裁决最终状态。
    /// 已提交终态时返回 false（取消确认对已终态操作无意义）。
    @discardableResult
    public func acknowledgeCancellation() -> Bool {
        lock.lock()
        if terminalOutcome != nil {
            lock.unlock()
            return false
        }
        cancellationRequestedFlag = true
        if cancellationAcknowledgedAtMs != nil {
            lock.unlock()
            return true
        }
        let nowMs = clock.nowMilliseconds
        cancellationAcknowledgedAtMs = nowMs
        lock.unlock()
        lifecycle?.operationDidAcknowledgeCancellation(self, atMilliseconds: nowMs)
        return true
    }

    /// 标记已收到取消请求（协调器 requestCancellation 路径；不代表终态）。
    func requestCancellationSignal() {
        lock.lock()
        let alreadyRequested = cancellationRequestedFlag
        cancellationRequestedFlag = true
        lock.unlock()
        if !alreadyRequested {
            lifecycle?.operationDidRequestCancellation(self)
        }
    }

    // MARK: 等待终态

    /// 等待唯一终态（含成功输出）；等待者自身被取消时抛
    /// `CancellationError`（确定性唤醒，不轮询）。
    public func waitForTerminal() async throws -> OperationTerminalOutcome<Output> {
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<OperationTerminalOutcome<Output>, Error>) in
                lock.lock()
                defer { lock.unlock() }
                if let terminalOutcome {
                    continuation.resume(returning: terminalOutcome)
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

    /// 等待唯一终态并解包成功输出；失败类终态抛出其结构化
    /// `PluginError`（cancelled / deadlineExceeded / outcomeUnknown 等）。
    public func result() async throws -> Output {
        let outcome = try await waitForTerminal()
        if case .succeeded(let output) = outcome {
            return output
        }
        throw outcome.error ?? PluginError.invalidState(
            "终态缺少错误信息", operationID: operationID
        )
    }

    // MARK: 内部实现

    /// 单一终态提交：先到者胜出；后续迟到回调一律忽略并进入诊断，
    /// 绝不覆盖或污染已提交终态。
    @discardableResult
    private func commit(_ outcome: OperationTerminalOutcome<Output>) -> Bool {
        lock.lock()
        if terminalOutcome != nil {
            lock.unlock()
            lifecycle?.operationDidDropLateResult(self, attemptedStatus: outcome.status)
            return false
        }
        terminalOutcome = outcome
        let pendingWaiters = Array(waiters.values)
        waiters.removeAll()
        lock.unlock()

        // 提交后撤销期限调度（幂等；调度器已触发的取消无副作用）。
        deadlineHandle?.cancel()
        // 先完成注册表移除与级联，再唤醒等待者。
        lifecycle?.operationDidCommitTerminal(self)
        for waiter in pendingWaiters {
            waiter.resume(returning: outcome)
        }
        return true
    }

    /// 级联取消：父操作终结/作用域关闭时对未终结子操作的裁决。
    /// readOnly/idempotentWrite → cancelled（可重算）；
    /// nonIdempotentWrite → outcomeUnknown（子操作被中断且结果未知，
    /// 保守裁决，禁止自动重试）。
    func cascadeCancelFromParent(reason: String) {
        if sideEffectClass.isOutcomeUnknownOnInterruption {
            commit(.outcomeUnknown(OperationTerminalAdjudication.unknownOutcomeError(
                message: "父操作已终结（\(reason)），子操作副作用结果不明，禁止自动重试",
                operationID: operationID
            )))
        } else {
            commit(.cancelled(OperationTerminalAdjudication.cascadeCancelledError(
                trigger: reason, sideEffectClass: sideEffectClass, operationID: operationID
            )))
        }
    }

    /// 旧代次失效：提交 staleGeneration 失败终态；此后迟到回调一律忽略。
    func invalidateAsStaleGeneration(reason: String) {
        commit(.failed(OperationTerminalAdjudication.staleGenerationError(
            reason: reason, operationID: operationID
        )))
    }

    /// 取消指定等待者（仅唤醒该等待者自身，幂等）。
    private func cancelWaiter(id: UUID) {
        lock.lock()
        let continuation = waiters.removeValue(forKey: id)
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }
}
