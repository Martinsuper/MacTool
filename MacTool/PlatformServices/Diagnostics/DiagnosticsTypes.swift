//
// DiagnosticsTypes.swift
// MacTool 插件平台 · PlatformServices 模块 · Diagnostics
//
// 诊断与健康治理基础类型（T28，docs/plugin-sdk-protocol.md 第 8.1/12 节）：
// - DiagnosticsClock：可注入单调时钟；生产使用系统单调时间，测试注入
//   虚拟时钟适配器，绝不使用真实等待；
// - FaultBoundary：原生进程内故障与外部进程故障的明确边界；
// - ProcessExitReason：正常退出 / 信号终止 / 超时强杀；
// - DiagnosticTimelineEvent：只记录身份、方法名、起止时间、终态与
//   错误类别，绝不包含命令请求/响应正文字段；
// - PluginHealthState：健康、连续崩溃暂停、原生残留隔离三态治理。
//

import Foundation
import PluginSDK

/// 诊断单调时钟：只读毫秒时间，禁止回拨语义由实现保证。
public protocol DiagnosticsClock: Sendable {
    /// 当前单调时间（毫秒）。
    func nowMilliseconds() -> Int64
}

/// 生产时钟：系统单调运行时间（`systemUptime`），不读取挂钟。
public struct SystemDiagnosticsClock: DiagnosticsClock {
    /// 公开构造。
    public init() {}

    public func nowMilliseconds() -> Int64 {
        Int64(ProcessInfo.processInfo.systemUptime * 1_000)
    }
}

/// 故障边界：原生不可清理残留与外部进程故障必须分开治理。
public enum FaultBoundary: String, Sendable, Hashable, Codable, CaseIterable {
    /// 原生插件进程内故障：残留无法在宿主内清理，需隔离至宿主重启。
    case nativeInProcess
    /// 外部插件进程故障：可独立结束进程并按策略恢复。
    case externalProcess

    /// 是否为原生进程内边界。
    public var isNative: Bool { self == .nativeInProcess }
}

/// 插件健康状态：崩溃暂停与原生残留隔离均拒绝激活。
public enum PluginHealthState: String, Sendable, Hashable, Codable, CaseIterable {
    /// 尚未观测到任何退出/运行记录。
    case unknown
    /// 未被暂停或隔离，可正常激活。
    case healthy
    /// 窗口内连续异常崩溃达到阈值，已暂停，需显式恢复。
    case pausedCrashLoop
    /// 原生残留隔离：仅宿主重启可清除，普通恢复不可放行。
    case quarantinedNativeResidual
}

/// 进程退出原因：正常退出、信号终止、超时强杀。
public enum ProcessExitReason: Sendable, Hashable {
    /// 正常/干净退出。
    case cleanExit
    /// 被信号终止（携带信号编号，如 SIGSEGV=11）。
    case signalled(Int32)
    /// 超时后被宿主强杀。
    case timeoutKilled

    /// 是否为干净退出。
    public var isClean: Bool {
        if case .cleanExit = self { return true }
        return false
    }

    /// 是否为非干净退场（信号终止或超时强杀）：计入崩溃窗口。
    public var isNonClean: Bool { !isClean }

    /// 信号编号；非信号终止返回 nil。
    public var signalNumber: Int32? {
        if case .signalled(let number) = self { return number }
        return nil
    }

    /// 稳定的类别名（用于诊断报告，不含任何正文）。
    public var codeName: String {
        switch self {
        case .cleanExit: return "cleanExit"
        case .signalled(let number): return "signal(\(number))"
        case .timeoutKilled: return "timeoutKilled"
        }
    }

    /// 报告中展示的退出类别名。
    public var exitKindName: String {
        switch self {
        case .cleanExit: return "cleanExit"
        case .signalled: return "signal"
        case .timeoutKilled: return "timeoutKilled"
        }
    }
}

/// 时间线操作终态类别：只表达类别，不携带正文。
public enum DiagnosticOutcome: String, Sendable, Hashable, Codable, CaseIterable {
    case succeeded
    case failed
    case cancelled
    case deadlineExceeded
    case crashed
    case unknown

    /// 由统一错误映射终态类别（副作用不明归 unknown）。
    public static func outcome(for error: PluginError) -> DiagnosticOutcome {
        switch error.kind {
        case .cancelled: return .cancelled
        case .deadlineExceeded: return .deadlineExceeded
        case .outcomeUnknown: return .unknown
        case .invalidState, .permissionDenied, .dependencyUnavailable,
             .resourceExpired, .quotaExceeded, .staleGeneration,
             .businessFailure, .revisionConflict:
            return .failed
        case nil:
            return error.isOutcomeUnknown ? .unknown : .failed
        }
    }

    /// 错误类别名（仅类别或应用错误码，绝不包含错误正文）。
    public static func errorCategory(for error: PluginError) -> String {
        if let kind = error.kind { return kind.rawValue }
        return "application:\(error.code)"
    }
}

/// 崩溃窗口策略：窗口毫秒内连续非干净退场达到阈值即暂停。
public struct CrashLoopPolicy: Sendable, Hashable {
    /// 滑动窗口（毫秒，≥1）。
    public let windowMilliseconds: Int64
    /// 窗口内触发暂停的连续非干净退场次数（≥1）。
    public let threshold: Int

    /// 公开构造：非法值收敛到下限，避免用异常表达宿主配置错误。
    public init(windowMilliseconds: Int64 = 60_000, threshold: Int = 3) {
        self.windowMilliseconds = max(1, windowMilliseconds)
        self.threshold = max(1, threshold)
    }

    /// 标准策略：60 秒窗口内连续 3 次非干净退场暂停。
    public static let standard = CrashLoopPolicy()
}

/// 插件健康快照：定位插件、代次、健康态、最近退出原因与残留计数。
public struct PluginHealthSnapshot: Sendable, Hashable {
    /// 插件命名空间 ID。
    public let pluginID: PluginID
    /// 最近观测到的运行代次。
    public let generation: GenerationID?
    /// 健康状态。
    public let state: PluginHealthState
    /// 当前窗口内连续非干净退场次数（已按窗口过期修剪）。
    public let crashCountInWindow: Int
    /// 最近进程退出原因。
    public let lastExitReason: ProcessExitReason?
    /// 最近一次观测的作用域回收残留（仅种类与数量）。
    public let lastResiduals: [ResourceResidualSummary]
    /// 最近故障边界。
    public let boundary: FaultBoundary?
    /// 快照观测时刻（单调毫秒）。
    public let updatedAtMilliseconds: Int64

    /// 残留总数。
    public var totalResidualCount: Int64 {
        lastResiduals.reduce(Int64(0)) { $0 + $1.count }
    }

    /// 公开构造。
    public init(
        pluginID: PluginID,
        generation: GenerationID? = nil,
        state: PluginHealthState = .unknown,
        crashCountInWindow: Int = 0,
        lastExitReason: ProcessExitReason? = nil,
        lastResiduals: [ResourceResidualSummary] = [],
        boundary: FaultBoundary? = nil,
        updatedAtMilliseconds: Int64 = 0
    ) {
        self.pluginID = pluginID
        self.generation = generation
        self.state = state
        self.crashCountInWindow = crashCountInWindow
        self.lastExitReason = lastExitReason
        self.lastResiduals = lastResiduals
        self.boundary = boundary
        self.updatedAtMilliseconds = updatedAtMilliseconds
    }
}

/// 操作时间线事件：无正文、无密钥字段。
///
/// `summary` 仅为经脱敏的诊断摘要（错误说明截断版）；方法名与错误
/// 类别同样在写入时间线时强制经过 `DiagnosticsRedactor`。
public struct DiagnosticTimelineEvent: Sendable, Hashable {
    /// 时间线内单调序号（存储分配，环形覆盖后旧序号不再可查）。
    public let sequence: Int64
    /// 插件命名空间 ID。
    public let pluginID: PluginID
    /// 运行代次（生命周期事件可为空）。
    public let generation: GenerationID?
    /// 操作标识（生命周期事件可为空）。
    public let operationID: OperationID?
    /// 方法名（如 `command.execute` 或具体命令 ID），已脱敏截断。
    public let methodName: String
    /// 故障边界。
    public let boundary: FaultBoundary
    /// 起始单调时刻（毫秒）。
    public let startedAtMilliseconds: Int64
    /// 结束单调时刻（毫秒）；未结束时为 nil。
    public let endedAtMilliseconds: Int64?
    /// 终态类别；进行中为 nil。
    public let outcome: DiagnosticOutcome?
    /// 错误类别名；成功或进行中为 nil。
    public let errorKind: String?
    /// 已脱敏诊断摘要（截断）；绝不含请求/响应正文与密钥。
    public let summary: String?

    /// 公开构造（通常由时间线存储创建并回填序号）。
    public init(
        sequence: Int64,
        pluginID: PluginID,
        generation: GenerationID?,
        operationID: OperationID?,
        methodName: String,
        boundary: FaultBoundary,
        startedAtMilliseconds: Int64,
        endedAtMilliseconds: Int64?,
        outcome: DiagnosticOutcome?,
        errorKind: String?,
        summary: String?
    ) {
        self.sequence = sequence
        self.pluginID = pluginID
        self.generation = generation
        self.operationID = operationID
        self.methodName = methodName
        self.boundary = boundary
        self.startedAtMilliseconds = startedAtMilliseconds
        self.endedAtMilliseconds = endedAtMilliseconds
        self.outcome = outcome
        self.errorKind = errorKind
        self.summary = summary
    }

    /// 是否仍在进行中（尚无终态）。
    public var isInFlight: Bool { outcome == nil }

    /// 耗时毫秒；未结束返回 nil，时钟异常时下限为 0。
    public var durationMilliseconds: Int64? {
        guard let endedAtMilliseconds else { return nil }
        return max(0, endedAtMilliseconds - startedAtMilliseconds)
    }
}
