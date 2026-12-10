//
// OperationTypes.swift
// MacTool 插件平台 · PluginKernel 模块 · Operations
//
// 操作与终态裁决的基础类型（docs/plugin-implementation-tasks.md T11；
// docs/plugin-sdk-protocol.md 第 4、8、9、12 节）：
// - ExecutionSideEffectClass：内核侧执行副作用分类（readOnly /
//   idempotentWrite / nonIdempotentWrite），与 CoreTypes 的
//   `EffectKind`（pure / localMutation / remoteMutation）互补：
//   命令与服务定义声明 EffectKind，宿主任务协调器按清单策略与宿主
//   限制映射为执行副作用分类，用于断线/超时/级联时的终态裁决；
// - OperationTerminalStatus / OperationTerminalOutcome：单一终态
//   （succeeded / failed / cancelled / expiredDeadline / outcomeUnknown），
//   每个操作由宿主原子提交一次终态，先到者胜出（第 9 节）；
// - OperationCancelAck：task.cancel 的确认（accepted /
//   alreadyFinished / notFound），确认不代表终态（第 9 节）；
// - 裁决规则：nonIdempotentWrite 在断线或超时且结果未知时提交
//   `outcomeUnknown`（SideEffectOutcome.unknown，禁止自动重试）；
//   readOnly 与 idempotentWrite 返回可重算的取消/超时/传输断线错误
//   （outcome 为 none）。
//

import Foundation
import PluginSDK

// MARK: - 执行副作用分类

/// 内核侧执行副作用分类（断线/超时/级联终态裁决依据）。
public enum ExecutionSideEffectClass: String, Sendable, Hashable, Codable, CaseIterable {
    /// 只读：无状态变更；取消/超时/断线一律可重算。
    case readOnly
    /// 幂等写入：状态变更可安全重放；取消/超时/断线可重算。
    case idempotentWrite
    /// 非幂等写入：结果未知时禁止自动重试，提交 unknown 终态。
    case nonIdempotentWrite

    /// 断线/超时且结果未知时是否必须按 unknown 裁决。
    public var isOutcomeUnknownOnInterruption: Bool {
        self == .nonIdempotentWrite
    }

    /// 中断后（取消/超时/断线）的重试建议：可重算类别为 safe，
    /// 非幂等写入为 never（宿主可进一步收紧）。
    public var interruptionRetryAdvice: RetryAdvice {
        self == .nonIdempotentWrite ? .never : .safe
    }
}

// MARK: - 终态

/// 终态类别：成功、错误失败、显式取消、期限超时与结果不明。
public enum OperationTerminalStatus: String, Sendable, Hashable, CaseIterable {
    /// 成功结果已提交（complete）。
    case succeeded
    /// 错误失败（fail，含旧代次失效 staleGeneration）。
    case failed
    /// 显式取消终态（cancel；父级联取消/作用域关闭取消同属此裁决族）。
    case cancelled
    /// 期限超时（expireDeadline；nonIdempotentWrite 归入 outcomeUnknown）。
    case expiredDeadline
    /// 副作用结果不明（outcomeUnknown；禁止自动重试）。
    case outcomeUnknown
}

/// 操作终态：`succeeded` 携带类型化输出，其余携带结构化 `PluginError`。
/// 每个操作只提交一次；先到者胜出，迟到提交一律忽略。
public enum OperationTerminalOutcome<Output: Sendable>: Sendable {
    /// 成功结果。
    case succeeded(Output)
    /// 错误失败。
    case failed(PluginError)
    /// 显式取消。
    case cancelled(PluginError)
    /// 期限超时（readOnly/idempotentWrite 裁决）。
    case expiredDeadline(PluginError)
    /// 副作用结果不明（nonIdempotentWrite 在断线/超时下的裁决）。
    case outcomeUnknown(PluginError)

    /// 终态类别。
    public var status: OperationTerminalStatus {
        switch self {
        case .succeeded: return .succeeded
        case .failed: return .failed
        case .cancelled: return .cancelled
        case .expiredDeadline: return .expiredDeadline
        case .outcomeUnknown: return .outcomeUnknown
        }
    }

    /// 失败类终态的结构化错误；成功终态返回 nil。
    public var error: PluginError? {
        switch self {
        case .succeeded: return nil
        case .failed(let error): return error
        case .cancelled(let error): return error
        case .expiredDeadline(let error): return error
        case .outcomeUnknown(let error): return error
        }
    }
}

// MARK: - 取消确认

/// task.cancel 的确认（第 9 节：确认不代表终态，不能替代原请求的
/// 最终响应）。
public enum OperationCancelAck: String, Sendable, Hashable, CaseIterable {
    /// 已收到取消信号（不代表终态）。
    case accepted
    /// 操作已提交终态，取消不再生效。
    case alreadyFinished
    /// 操作未知。
    case notFound
}

// MARK: - 观察快照

/// 操作登记快照（观察者/诊断用；不含正文与密钥）。
public struct OperationSnapshot: Sendable, Hashable {
    /// 操作标识。
    public let operationID: OperationID
    /// 插件命名空间 ID。
    public let pluginID: PluginID
    /// 运行代次。
    public let generation: GenerationID
    /// 可选父操作标识。
    public let parentOperationID: OperationID?
    /// 执行副作用分类。
    public let sideEffectClass: ExecutionSideEffectClass
    /// 绝对单调截止期限（毫秒）。
    public let deadlineMilliseconds: Int64
    /// 创建时生效的预算毫秒（子操作已被父期限裁剪）。
    public let grantedBudgetMilliseconds: Int64
}

/// 终态提交快照（观察者/诊断用）。
public struct OperationTerminalSnapshot: Sendable, Hashable {
    /// 操作标识。
    public let operationID: OperationID
    /// 终态类别。
    public let status: OperationTerminalStatus
    /// 失败类终态的结构化错误；成功终态为 nil。
    public let error: PluginError?
}

// MARK: - 终态裁决

/// 终态裁决规则（第 9、12 节）：按副作用事实分类构造结构化错误。
/// 裁决只产出 PluginError，终态提交与"先到者胜出"由操作句柄保证。
enum OperationTerminalAdjudication {
    /// 显式取消终态错误：宿主断言未发生副作用（outcome: none）；
    /// 可重算类别 retry: safe，非幂等写入 retry: never。
    static func cancelledError(
        reason: String,
        sideEffectClass: ExecutionSideEffectClass,
        operationID: OperationID
    ) -> PluginError {
        PluginError(
            kind: .cancelled,
            message: cancelledMessage(reason: reason, detail: "操作已被取消"),
            outcome: .none,
            retry: sideEffectClass.interruptionRetryAdvice,
            operationID: operationID
        )
    }

    /// 父操作终结/作用域关闭的级联取消错误。
    static func cascadeCancelledError(
        trigger: String,
        sideEffectClass: ExecutionSideEffectClass,
        operationID: OperationID
    ) -> PluginError {
        PluginError(
            kind: .cancelled,
            message: cancelledMessage(reason: trigger, detail: "父操作已终结，子操作被级联取消"),
            outcome: .none,
            retry: sideEffectClass.interruptionRetryAdvice,
            operationID: operationID
        )
    }

    /// 期限超时裁决：nonIdempotentWrite 且结果未知 → outcomeUnknown
    /// （SideEffectOutcome.unknown，禁止自动重试）；可重算类别 →
    /// deadlineExceeded（outcome: none，retry: safe，可按策略新建
    /// 重试操作）。
    static func deadlineExpiredError(
        sideEffectClass: ExecutionSideEffectClass,
        operationID: OperationID
    ) -> PluginError {
        if sideEffectClass.isOutcomeUnknownOnInterruption {
            return unknownOutcomeError(
                message: "操作期限到达且副作用结果不明，禁止自动重试",
                operationID: operationID
            )
        }
        return PluginError(
            kind: .deadlineExceeded,
            message: "操作期限到达（operationID: \(operationID.rawValue)）",
            outcome: .none,
            retry: .safe,
            operationID: operationID
        )
    }

    /// 断线/崩溃通知裁决：nonIdempotentWrite → outcomeUnknown；
    /// readOnly/idempotentWrite → dependencyUnavailable（传输断线，
    /// 可重算，outcome: none，retry: safe）。
    static func disconnectedError(
        reason: String,
        sideEffectClass: ExecutionSideEffectClass,
        operationID: OperationID
    ) -> PluginError {
        if sideEffectClass.isOutcomeUnknownOnInterruption {
            return unknownOutcomeError(
                message: "连接断线且副作用结果不明（\(reason)），禁止自动重试",
                operationID: operationID
            )
        }
        return PluginError(
            kind: .dependencyUnavailable,
            message: "传输断线，操作可重算（\(reason)）",
            outcome: .none,
            retry: .safe,
            operationID: operationID
        )
    }

    /// 旧代次失效错误（staleGeneration）：旧代次的操作不再生效。
    static func staleGenerationError(
        reason: String,
        operationID: OperationID
    ) -> PluginError {
        PluginError.staleGeneration(
            "运行代次已失效（\(reason)），旧代次操作不再生效",
            operationID: operationID
        )
    }

    /// 级联取消的终态类别：可重算类别为 cancelled；
    /// 非幂等写入子操作被中断且结果未知，按 unknown 裁决（保守）。
    static func cascadeStatus(
        sideEffectClass: ExecutionSideEffectClass
    ) -> OperationTerminalStatus {
        sideEffectClass.isOutcomeUnknownOnInterruption ? .outcomeUnknown : .cancelled
    }

    /// unknown 终态错误（kind: outcomeUnknown，outcome: unknown，
    /// retry: never）。
    static func unknownOutcomeError(
        message: String,
        operationID: OperationID
    ) -> PluginError {
        PluginError.outcomeUnknown(message, operationID: operationID)
    }

    /// 取消诊断消息（不含正文与密钥；通过 operationID 关联）。
    private static func cancelledMessage(reason: String, detail: String) -> String {
        let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedReason.isEmpty {
            return detail
        }
        return "\(detail)：\(trimmedReason)"
    }
}
