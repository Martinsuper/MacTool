//
// ErrorAndEffectTypes.swift
// MacTool 插件平台 · CoreTypes 模块
//
// 错误模型与副作用分类（docs/plugin-sdk-protocol.md 第 5、12 节）：
// - PlatformErrorKind：保留错误类别，与保留 RPC code 一一对应；
// - ApplicationErrorCode：应用错误使用非保留的正整数代码；
// - EffectKind：pure / localMutation / remoteMutation，插件不能单方面
//   提升为可安全重试；
// - SideEffectOutcome：none / committed / unknown，表达副作用事实；
// - RetryAdvice：never / safe / afterUserAction，宿主可进一步收紧。
// - JSON-RPC 标准 code（-32700 等）与消息 DTO 属于 T05，此处不实现。
//

/// 副作用类别：命令与服务定义必须声明。
public enum EffectKind: String, Sendable, Codable, Hashable, CaseIterable {
    /// 纯计算：可取消、可重试。
    case pure
    /// 本地状态变更（如剪贴板、设置）。
    case localMutation
    /// 远端状态变更（如上传、第三方写入）。
    case remoteMutation

    /// 是否涉及状态变更。
    public var isMutating: Bool { self != .pure }
}

/// 副作用事实：终态裁决以已知副作用为准。
public enum SideEffectOutcome: String, Sendable, Codable, Hashable, CaseIterable {
    /// 确认未发生副作用。
    case none
    /// 副作用已提交并被确认。
    case committed
    /// 副作用结果不明；禁止自动重试。
    case unknown
}

/// 重试建议：宿主可进一步收紧，不能只凭 Provider 声称 safe 就重放写操作。
public enum RetryAdvice: String, Sendable, Codable, Hashable, CaseIterable {
    /// 不可重试。
    case never
    /// 可安全重试（纯计算或已确认幂等）。
    case safe
    /// 需用户操作后才能重试。
    case afterUserAction
}

/// 保留 RPC code 常量（docs/plugin-sdk-protocol.md 第 12 节）。
public enum ReservedRPCCode {
    public static let invalidState = 1001
    public static let permissionDenied = 1002
    public static let dependencyUnavailable = 1003
    public static let cancelled = 1004
    public static let deadlineExceeded = 1005
    public static let resourceExpired = 1006
    public static let quotaExceeded = 1007
    public static let outcomeUnknown = 1008
    public static let staleGeneration = 1009
    public static let businessFailure = 1100
    public static let revisionConflict = 1101
}

/// 保留错误类别：kind 与保留 RPC code 一一对应。
public enum PlatformErrorKind: String, Sendable, Codable, Hashable, CaseIterable {
    case invalidState
    case permissionDenied
    case dependencyUnavailable
    case cancelled
    case deadlineExceeded
    case resourceExpired
    case quotaExceeded
    case outcomeUnknown
    case staleGeneration
    case businessFailure
    case revisionConflict

    /// 对应的保留 RPC code。
    public var reservedRPCCode: Int {
        switch self {
        case .invalidState: return ReservedRPCCode.invalidState
        case .permissionDenied: return ReservedRPCCode.permissionDenied
        case .dependencyUnavailable: return ReservedRPCCode.dependencyUnavailable
        case .cancelled: return ReservedRPCCode.cancelled
        case .deadlineExceeded: return ReservedRPCCode.deadlineExceeded
        case .resourceExpired: return ReservedRPCCode.resourceExpired
        case .quotaExceeded: return ReservedRPCCode.quotaExceeded
        case .outcomeUnknown: return ReservedRPCCode.outcomeUnknown
        case .staleGeneration: return ReservedRPCCode.staleGeneration
        case .businessFailure: return ReservedRPCCode.businessFailure
        case .revisionConflict: return ReservedRPCCode.revisionConflict
        }
    }

    /// 由保留 RPC code 反查错误类别；非保留 code 返回 nil。
    public init?(reservedRPCCode: Int) {
        guard let kind = Self.allCases.first(where: { $0.reservedRPCCode == reservedRPCCode }) else {
            return nil
        }
        self = kind
    }
}

/// 应用错误代码错误：仅允许非保留的正整数。
public enum ApplicationErrorCodeError: Error, Equatable, Sendable {
    /// 0 或负数。
    case nonPositive
    /// 与保留错误类别对应的 code 冲突。
    case reserved(Int)
}

/// 应用错误代码：非保留的正整数；错误 `details` 按 schema 校验（T03/T05）。
public struct ApplicationErrorCode: Hashable, Sendable, Codable, CustomStringConvertible {
    /// 正整数 code 值。
    public let value: Int

    /// 公开构造：拒绝 0、负数与保留 code。
    public init(_ value: Int) throws {
        guard value > 0 else { throw ApplicationErrorCodeError.nonPositive }
        guard PlatformErrorKind(reservedRPCCode: value) == nil else {
            throw ApplicationErrorCodeError.reserved(value)
        }
        self.value = value
    }

    public var description: String { "\(value)" }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(Int.self)
        do {
            try self.init(raw)
        } catch let error as ApplicationErrorCodeError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "应用错误代码被拒绝：\(error)"
            ))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}
