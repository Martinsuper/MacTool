//
// RPCChannelError.swift
// MacTool 插件平台 · ExtensionTransport 模块 · RPC
//
// 双向 RPC 通道的结构化错误（docs/plugin-sdk-protocol.md 第 6、9、12、13 节）：
// - 断线统一唤醒：传输 EOF、读/写故障、帧层污染与本地 close() 都以
//   `closed(RPCCloseReason)` 一次性唤醒全部在途 PendingRequest 等待者，
//   绝不挂死、绝不泄漏续体；
// - 有界队列与并发槽位超限以 `quotaExceeded(RPCQuotaViolation)` 结构化
//   拒绝（不无界堆积；第 13 节每方向在途请求配额与控制预留槽位）；
// - 请求期限到期以 `deadlineExceeded` 结构化唤醒对应等待者；
// - 处理器可抛 `RPCRequestFailure` 结构化失败（第 12 节错误模型：
//   code 三层区分 + 结构化 ErrorData）；
// - `RPCResponseError` 是 call 便捷层把对端 error 响应转成的 Swift 错误。
//

import Foundation
import PluginSDK

// MARK: - 车道

/// 出站/入站车道：控制通道与普通业务通道（控制优先调度）。
public enum RPCLane: Sendable, Hashable, CaseIterable, CustomStringConvertible {
    /// 控制通道：生命周期、健康、取消等控制消息与传输内置控制方法。
    case control
    /// 普通业务通道：命令、服务、能力、流式、资源与设置等业务消息。
    case business

    public var description: String {
        switch self {
        case .control: return "control"
        case .business: return "business"
        }
    }
}

// MARK: - 断线原因

/// 通道断线原因（结构化断开错误携带，供等待者与诊断区分）。
public enum RPCCloseReason: Equatable, Sendable, CustomStringConvertible {
    /// 传输 EOF：读循环收到 nil（对端挂断或线路断开）。
    case transportEOF
    /// 读取故障（非 EOF 的读取错误，含任务取消）。
    case readFailure(description: String)
    /// 写端故障：出站帧 sink 抛错（管道断裂、写关闭等）。
    case writeFailure
    /// 帧层污染/错帧：Content-Length 帧解析或消息信封解析失败（立即断开）。
    case framingFailure(description: String)
    /// 本地 close() 主动关闭。
    case closedLocally

    public var description: String {
        switch self {
        case .transportEOF: return "传输 EOF"
        case .readFailure(let description): return "读取故障：\(description)"
        case .writeFailure: return "写端故障"
        case .framingFailure(let description): return "帧层失败：\(description)"
        case .closedLocally: return "本地关闭"
        }
    }
}

// MARK: - 配额违规

/// 有界队列/并发槽位超限的结构化分类。
public enum RPCQuotaViolation: Equatable, Sendable, CustomStringConvertible {
    /// 出站业务在途请求数超过（maxRequestsInFlight - reservedControlSlots）。
    case outboundBusinessSlotsExhausted(limit: Int)
    /// 出站控制请求数与业务合计超过 maxRequestsInFlight。
    case outboundControlSlotsExhausted(limit: Int)
    /// 出站业务帧队列已满（写端慢于提交时背压）。
    case outboundBusinessQueueFull(limit: Int)
    /// 出站控制帧队列已满。
    case outboundControlQueueFull(limit: Int)
    /// 入站业务处理器并发槽位已满（结构化拒绝，不排队堆积）。
    case inboundBusinessHandlersExhausted(limit: Int)
    /// 入站控制处理器并发槽位已满。
    case inboundControlHandlersExhausted(limit: Int)

    public var description: String {
        switch self {
        case .outboundBusinessSlotsExhausted(let limit):
            return "出站业务在途请求已达上限 \(limit)（控制预留槽位除外）"
        case .outboundControlSlotsExhausted(let limit):
            return "出站在途请求总数已达上限 \(limit)"
        case .outboundBusinessQueueFull(let limit):
            return "出站业务帧队列已满（上限 \(limit)）"
        case .outboundControlQueueFull(let limit):
            return "出站控制帧队列已满（上限 \(limit)）"
        case .inboundBusinessHandlersExhausted(let limit):
            return "入站业务处理器并发已达上限 \(limit)"
        case .inboundControlHandlersExhausted(let limit):
            return "入站控制处理器并发已达上限 \(limit)"
        }
    }
}

// MARK: - 通道错误

/// 双向 RPC 通道错误：断线、配额拒绝、期限到期与方法使用违规。
public enum RPCChannelError: Error, Equatable, Sendable, CustomStringConvertible {
    /// 断线：以结构化原因唤醒（断线统一唤醒的唯一错误形态）。
    case closed(RPCCloseReason)
    /// 有界队列/槽位超限的结构化拒绝。
    case quotaExceeded(RPCQuotaViolation)
    /// 请求期限到期（响应未在期限前返回）。
    case deadlineExceeded(method: String)
    /// "rpc." 保留前缀仅允许传输内置控制方法，其余一律拒绝发送。
    case reservedMethodForbidden(String)
    /// 参数/用法非法。
    case invalidArgument(String)

    public var description: String {
        switch self {
        case .closed(let reason): return "通道已关闭（\(reason)）"
        case .quotaExceeded(let violation): return "配额超限：\(violation)"
        case .deadlineExceeded(let method): return "请求 \(method) 期限已到，响应未返回"
        case .reservedMethodForbidden(let method): return "保留前缀方法 \(method) 禁止通过业务层发送"
        case .invalidArgument(let message): return "非法参数：\(message)"
        }
    }
}

// MARK: - 处理器结构化失败

/// 入站处理器可抛出的结构化失败（第 12 节错误模型）：
/// code 三层区分（标准 / 平台保留 / 应用业务）+ message + data。
public struct RPCRequestFailure: Error, Sendable, Hashable, CustomStringConvertible {
    /// 错误 code（三层区分）。
    public let code: ProtocolErrorCode
    /// 人类可读说明（不带堆栈、路径、正文与密钥）。
    public let message: String
    /// 结构化/诊断 data。
    public let data: JSONValue?

    /// 公开构造：code 与 data 组合按 JSONRPCError 规则校验。
    public init(code: ProtocolErrorCode, message: String, data: JSONValue? = nil) throws {
        _ = try JSONRPCError(code: code, message: message, data: data)
        self.code = code
        self.message = message
        self.data = data
    }

    /// 模块内已验证构造：标准 code 且不携带 data 时 JSONRPCError 校验
    /// 恒通过（标准错误 data 为 nil 时直接返回），故供进程侧错误转换
    /// 在不可失败路径安全构造，替代强行解包；禁止用于其他组合。
    init(validatedStandardCode code: JSONRPCStandardCode, message: String) {
        self.code = .standard(code)
        self.message = message
        self.data = nil
    }

    public var description: String {
        "RPCRequestFailure(code: \(code.rawValue), message: \(message))"
    }
}

// MARK: - 对端 error 响应

/// `call` 便捷层把对端 error 响应转成的 Swift 错误（保留完整响应）。
public struct RPCResponseError: Error, Sendable, Hashable, CustomStringConvertible {
    /// 线上整型 code。
    public let code: Int
    /// 错误说明。
    public let message: String
    /// 原始 data。
    public let data: JSONValue?
    /// 完整响应（含 id 与结构化 errorData）。
    public let response: JSONRPCResponse

    public init(code: Int, message: String, data: JSONValue?, response: JSONRPCResponse) {
        self.code = code
        self.message = message
        self.data = data
        self.response = response
    }

    public var description: String {
        "RPCResponseError(code: \(code), message: \(message))"
    }
}
