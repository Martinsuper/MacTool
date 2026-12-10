//
// PluginError.swift
// MacTool 插件平台 · PluginSDK 模块 · Public
//
// 统一 SDK 错误类型（docs/plugin-sdk-protocol.md 第 12 节）：
// - PluginError 是插件侧唯一公开错误类型：统一映射平台保留错误类别
//   （PlatformErrorKind，code 1001–1009/1100–1101）与应用业务错误
//   （ApplicationErrorCode，非保留正整数）；
// - 每个错误都表达副作用事实（SideEffectOutcome）与重试建议
//   （RetryAdvice）；宿主可进一步收紧，不能只凭声明 safe 重放写操作；
// - `errorData` 映射到 T05 固化的结构化 ErrorData；应用错误的 kind
//   默认按 businessFailure 归类（ErrorData.kind 非可选）；
// - 诊断消息不携带原始堆栈、文件私有路径、正文或密钥；诊断通过
//   operationID 关联。全部失败以抛错/返回值表达，绝不使用
//   fatalError/precondition 处理插件输入。
//

import CoreTypes
import Foundation

/// 统一 SDK 错误类型：平台保留错误与应用业务错误的公开封装。
/// `Sendable`/`Hashable`，可跨并发域传递与比较；相等语义为全部
/// 诊断字段的结构相等。
public struct PluginError: Error, Sendable, Hashable, CustomStringConvertible {
    /// 错误来源：平台保留类别或应用业务代码。
    public enum Source: Sendable, Hashable {
        /// 平台保留错误：kind 与保留 RPC code 一一对应。
        case platform(PlatformErrorKind)
        /// 应用业务错误：非保留的正整数代码。
        case application(ApplicationErrorCode)
    }

    /// 错误来源。
    public let source: Source
    /// 人类可读说明（不带堆栈、路径、正文与密钥）。
    public let message: String
    /// 副作用事实：none / committed / unknown。
    public let outcome: SideEffectOutcome
    /// 重试建议：never / safe / afterUserAction。
    public let retry: RetryAdvice
    /// 关联操作标识（取消、期限等错误可关联原操作）。
    public let operationID: OperationID?
    /// 按 schema 校验的附加细节。
    public let details: JSONValue?

    /// 平台保留错误构造。
    public init(
        kind: PlatformErrorKind,
        message: String,
        outcome: SideEffectOutcome = .none,
        retry: RetryAdvice = .never,
        operationID: OperationID? = nil,
        details: JSONValue? = nil
    ) {
        self.source = .platform(kind)
        self.message = message
        self.outcome = outcome
        self.retry = retry
        self.operationID = operationID
        self.details = details
    }

    /// 应用业务错误构造；code 必须是已校验的非保留正整数。
    public init(
        applicationCode: ApplicationErrorCode,
        message: String,
        outcome: SideEffectOutcome = .none,
        retry: RetryAdvice = .never,
        operationID: OperationID? = nil,
        details: JSONValue? = nil
    ) {
        self.source = .application(applicationCode)
        self.message = message
        self.outcome = outcome
        self.retry = retry
        self.operationID = operationID
        self.details = details
    }

    // MARK: - 诊断属性

    /// 平台保留错误类别；应用业务错误返回 nil。
    public var kind: PlatformErrorKind? {
        if case .platform(let platformKind) = source { return platformKind }
        return nil
    }

    /// 应用业务错误代码；平台保留错误返回 nil。
    public var applicationCode: ApplicationErrorCode? {
        if case .application(let code) = source { return code }
        return nil
    }

    /// 线上整型 code：平台保留 code 或应用正整数 code。
    public var code: Int {
        switch source {
        case .platform(let platformKind): return platformKind.reservedRPCCode
        case .application(let applicationCode): return applicationCode.value
        }
    }

    /// 副作用是否结果不明（禁止自动重试）。
    public var isOutcomeUnknown: Bool { outcome == .unknown }

    /// 映射到协议层结构化 ErrorData；应用错误的 kind 按
    /// businessFailure 归类（第 12 节：平台/应用错误必须携带结构化数据）。
    public var errorData: ErrorData {
        ErrorData(
            kind: kind ?? .businessFailure,
            operationID: operationID,
            outcome: outcome,
            retry: retry,
            details: details
        )
    }

    public var description: String {
        "PluginError(code: \(code), kind: \(kind?.rawValue ?? "application"), "
            + "outcome: \(outcome.rawValue), retry: \(retry.rawValue)) — \(message)"
    }

    // MARK: - 便捷构造（固定 outcome/retry 语义）

    /// cancelled（1004）：操作在提交终态前被取消。
    public static func cancelled(
        _ message: String, operationID: OperationID? = nil, details: JSONValue? = nil
    ) -> PluginError {
        PluginError(kind: .cancelled, message: message, outcome: .none, retry: .never, operationID: operationID, details: details)
    }

    /// deadlineExceeded（1005）：期限到达；纯计算可按策略新建重试操作。
    public static func deadlineExceeded(
        _ message: String, operationID: OperationID? = nil, retry: RetryAdvice = .never,
        details: JSONValue? = nil
    ) -> PluginError {
        PluginError(kind: .deadlineExceeded, message: message, outcome: .none, retry: retry, operationID: operationID, details: details)
    }

    /// permissionDenied（1002）：能力、权限或授权不足。
    public static func permissionDenied(
        _ message: String, operationID: OperationID? = nil, details: JSONValue? = nil
    ) -> PluginError {
        PluginError(kind: .permissionDenied, message: message, outcome: .none, retry: .afterUserAction, operationID: operationID, details: details)
    }

    /// dependencyUnavailable（1003）：依赖服务或账户不可用。
    public static func dependencyUnavailable(
        _ message: String, operationID: OperationID? = nil, details: JSONValue? = nil
    ) -> PluginError {
        PluginError(kind: .dependencyUnavailable, message: message, operationID: operationID, details: details)
    }

    /// quotaExceeded（1007）：额度或并发超出限制。
    public static func quotaExceeded(
        _ message: String, operationID: OperationID? = nil, details: JSONValue? = nil
    ) -> PluginError {
        PluginError(kind: .quotaExceeded, message: message, operationID: operationID, details: details)
    }

    /// resourceExpired（1006）：租约或句柄过期。
    public static func resourceExpired(
        _ message: String, operationID: OperationID? = nil, details: JSONValue? = nil
    ) -> PluginError {
        PluginError(kind: .resourceExpired, message: message, operationID: operationID, details: details)
    }

    /// staleGeneration（1009）：旧代次的回调或结果，不再生效。
    public static func staleGeneration(
        _ message: String, operationID: OperationID? = nil, details: JSONValue? = nil
    ) -> PluginError {
        PluginError(kind: .staleGeneration, message: message, operationID: operationID, details: details)
    }

    /// invalidState（1001）：状态机或调用形态非法。
    public static func invalidState(
        _ message: String, operationID: OperationID? = nil, details: JSONValue? = nil
    ) -> PluginError {
        PluginError(kind: .invalidState, message: message, operationID: operationID, details: details)
    }

    /// outcomeUnknown（1008）：副作用结果不明；禁止自动重试。
    public static func outcomeUnknown(
        _ message: String, operationID: OperationID? = nil, details: JSONValue? = nil
    ) -> PluginError {
        PluginError(kind: .outcomeUnknown, message: message, outcome: .unknown, retry: .never, operationID: operationID, details: details)
    }

    /// businessFailure（1100）：业务失败；重试建议由调用方声明。
    public static func businessFailure(
        _ message: String, retry: RetryAdvice = .never,
        operationID: OperationID? = nil, details: JSONValue? = nil
    ) -> PluginError {
        PluginError(kind: .businessFailure, message: message, outcome: .none, retry: retry, operationID: operationID, details: details)
    }

    /// revisionConflict（1101）：配置并发写入版本冲突；不静默覆盖。
    public static func revisionConflict(
        _ message: String, operationID: OperationID? = nil, details: JSONValue? = nil
    ) -> PluginError {
        PluginError(kind: .revisionConflict, message: message, operationID: operationID, details: details)
    }
}
