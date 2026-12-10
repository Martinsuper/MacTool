//
// ControlMessages.swift
// MacTool 插件平台 · PluginSDK 模块 · Protocol
//
// 取消、进度与流式正文方法 DTO（docs/plugin-sdk-protocol.md 第 8.1、
// 9、10 节）：
// - task.cancel：取消确认 accepted / alreadyFinished / notFound，
//   确认不代表终态，不能替代原请求的最终响应；
// - task.progress：通知无响应；fraction 为 0...1 有限数字，message
//   最长 256 个 Unicode 码点，至少包含一个进度字段；
// - stream.append：seq 从 1 连续递增，单块正文最多 32 KiB UTF-8；
//   确认表示交付有界消费者，不是磁盘持久化。
//

import CoreTypes
import Foundation

// MARK: - task.cancel

/// 取消确认。
public enum CancellationAck: String, CaseIterable, Sendable, Hashable, Codable {
    /// 已收到取消信号（不代表终态）。
    case accepted
    /// 操作已完成，取消不再生效。
    case alreadyFinished
    /// 操作未知。
    case notFound
}

/// 取消请求：目标是 operationID；取消请求有自己的 RPC ID。
public struct TaskCancelParams: ProtocolDTO {
    /// 取消原因文本上限。
    static let reasonMaxCodePoints = 128

    /// 操作上下文。
    public let context: OperationWireContext
    /// 取消原因（诊断用）。
    public let reason: String

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        let context = try OperationWireContext(
            json: try ProtocolJSON.require(object, "context", path: path),
            path: path.appending(key: "context")
        )
        let reason = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "reason", path: path),
            path: path.appending(key: "reason"), maxCodePoints: Self.reasonMaxCodePoints
        )
        self.context = context
        self.reason = reason
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "context": context.jsonRepresentation,
            "reason": .string(reason)
        ])
    }
}

/// 取消结果：操作标识与取消确认。
public struct TaskCancelResult: ProtocolDTO {
    /// 目标操作标识。
    public let operationID: OperationID
    /// 取消确认。
    public let ack: CancellationAck

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        let operationID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "operationID", path: path),
            path: path.appending(key: "operationID"), role: OperationIDRole.self
        )
        let ack = try ProtocolJSON.enumCase(
            try ProtocolJSON.require(object, "ack", path: path),
            path: path.appending(key: "ack"), allowed: CancellationAck.allCases
        )
        self.operationID = operationID
        self.ack = ack
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "operationID": .string(operationID.rawValue),
            "ack": .string(ack.rawValue)
        ])
    }
}

// MARK: - task.progress

/// 进度通知参数：至少包含一个进度字段；通知无响应。
public struct TaskProgressParams: ProtocolDTO {
    /// 操作上下文。
    public let context: OperationWireContext
    /// 完成比例 0...1（有限数字）；未知总量时省略。
    public let fraction: Double?
    /// 进度说明（≤ 256 码点，可缺省）。
    public let message: String?

    public init(
        context: OperationWireContext, fraction: Double?, message: String?
    ) throws {
        if fraction == nil, message == nil {
            throw ProtocolDecodeError(
                path: .root, message: "task.progress 至少包含 fraction 与 message 之一"
            )
        }
        if let fraction, !(fraction >= 0 && fraction <= 1 && fraction.isFinite) {
            throw ProtocolDecodeError(
                path: .root.appending(key: "fraction"), message: "fraction 必须为 0...1 的有限数字"
            )
        }
        if let message, message.unicodeScalars.count > ProtocolQuotas.progressMessageMaxCodePoints {
            throw ProtocolDecodeError(
                path: .root.appending(key: "message"),
                message: "message 超过 \(ProtocolQuotas.progressMessageMaxCodePoints) 码点"
            )
        }
        self.context = context
        self.fraction = fraction
        self.message = message
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        let context = try OperationWireContext(
            json: try ProtocolJSON.require(object, "context", path: path),
            path: path.appending(key: "context")
        )
        var fraction: Double?
        if let raw = ProtocolJSON.optional(object, "fraction") {
            fraction = try ProtocolJSON.finiteNumber(
                raw, path: path.appending(key: "fraction")
            )
        }
        var message: String?
        if let raw = ProtocolJSON.optional(object, "message") {
            message = try ProtocolJSON.string(
                raw, path: path.appending(key: "message"),
                maxCodePoints: ProtocolQuotas.progressMessageMaxCodePoints
            )
        }
        // 至少包含一个进度字段。
        if fraction == nil, message == nil {
            throw ProtocolDecodeError(
                path: path, message: "task.progress 至少包含 fraction 与 message 之一"
            )
        }
        if let fraction, !(fraction >= 0 && fraction <= 1 && fraction.isFinite) {
            throw ProtocolDecodeError(
                path: path.appending(key: "fraction"),
                message: "fraction 必须为 0...1 的有限数字"
            )
        }
        self.context = context
        self.fraction = fraction
        self.message = message
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = ["context": context.jsonRepresentation]
        if let fraction {
            object["fraction"] = try? JSONValue.double(fraction)
        }
        if let message { object["message"] = .string(message) }
        return .object(object)
    }
}

// MARK: - stream.append

/// 流式正文追加请求：同流序号从 1 连续递增，单块最多 32 KiB UTF-8。
public struct StreamAppendParams: ProtocolDTO {
    /// params 对象允许的字段。
    static let allowedFields: Set<String> = ["context", "streamID", "seq", "text"]

    /// 操作上下文。
    public let context: OperationWireContext
    /// 宿主授权的流标识。
    public let streamID: StreamID
    /// 流内序号（≥ 1，同流连续递增）。
    public let seq: Int64
    /// 正文块（≤ 32 KiB UTF-8）。
    public let text: String

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        let context = try OperationWireContext(
            json: try ProtocolJSON.require(object, "context", path: path),
            path: path.appending(key: "context")
        )
        let streamID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "streamID", path: path),
            path: path.appending(key: "streamID"), role: StreamIDRole.self
        )
        let seq = try ProtocolJSON.integer(
            try ProtocolJSON.require(object, "seq", path: path),
            path: path.appending(key: "seq"), minimum: 1
        )
        let text = try ProtocolJSON.utf8BoundedString(
            try ProtocolJSON.require(object, "text", path: path),
            path: path.appending(key: "text"), maxBytes: ProtocolQuotas.maxStreamChunkBytes
        )
        self.context = context
        self.streamID = streamID
        self.seq = seq
        self.text = text
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "context": context.jsonRepresentation,
            "streamID": .string(streamID.rawValue),
            "seq": .number(.int(seq)),
            "text": .string(text)
        ])
    }
}

/// 流式正文确认：确认表示交付有界消费者，不是磁盘持久化。
public struct StreamAppendResult: ProtocolDTO {
    /// result 对象允许的字段。
    static let allowedFields: Set<String> = ["operationID", "streamID", "ackSeq"]

    /// 操作标识。
    public let operationID: OperationID
    /// 流标识。
    public let streamID: StreamID
    /// 已确认的最大序号（≥ 1）。
    public let ackSeq: Int64

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(object, allowed: Self.allowedFields, path: path)
        let operationID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "operationID", path: path),
            path: path.appending(key: "operationID"), role: OperationIDRole.self
        )
        let streamID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "streamID", path: path),
            path: path.appending(key: "streamID"), role: StreamIDRole.self
        )
        let ackSeq = try ProtocolJSON.integer(
            try ProtocolJSON.require(object, "ackSeq", path: path),
            path: path.appending(key: "ackSeq"), minimum: 1
        )
        self.operationID = operationID
        self.streamID = streamID
        self.ackSeq = ackSeq
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "operationID": .string(operationID.rawValue),
            "streamID": .string(streamID.rawValue),
            "ackSeq": .number(.int(ackSeq))
        ])
    }
}
