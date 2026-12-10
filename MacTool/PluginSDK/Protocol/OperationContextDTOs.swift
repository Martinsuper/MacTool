//
// OperationContextDTOs.swift
// MacTool 插件平台 · PluginSDK 模块 · Protocol
//
// 操作上下文与调用结果封装（docs/plugin-sdk-protocol.md 第 2、8 节）：
// - OperationWireContext：业务、能力、资源与流式请求必须携带的完整
//   操作上下文；remainingBudgetMs 为剩余毫秒预算，非负且不超过
//   宿主总预算上限（第 13 节：最多 1 小时）；
// - StreamDescriptor / StreamDeliverySummary：宿主分配的流与结果
//   lastSeq 摘要；
// - InvocationResult：command.execute 与 service.invoke 共用的成功
//   结果封装（operationID、output、streams、可选 warnings）。
//

import CoreTypes
import Foundation

/// 操作上下文（线上结构）：会话、代次与操作标识不混用。
/// 生命周期控制使用会话与代次；初始化阶段没有运行代次。
public struct OperationWireContext: ProtocolDTO {
    /// 会话标识（宿主生成，连接内唯一）。
    public let sessionID: SessionID
    /// 运行代次（每次激活唯一）。
    public let generation: GenerationID
    /// 操作标识（宿主任务协调器生成）。
    public let operationID: OperationID
    /// 可选父操作标识（子操作由内核核验归属）。
    public let parentOperationID: OperationID?
    /// 剩余毫秒预算；非负且 ≤ 宿主总预算上限。
    public let remainingBudgetMs: Int64

    public init(
        sessionID: SessionID, generation: GenerationID, operationID: OperationID,
        parentOperationID: OperationID? = nil, remainingBudgetMs: Int64
    ) {
        self.sessionID = sessionID
        self.generation = generation
        self.operationID = operationID
        self.parentOperationID = parentOperationID
        self.remainingBudgetMs = remainingBudgetMs
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        let sessionID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "sessionID", path: path),
            path: path.appending(key: "sessionID"), role: SessionIDRole.self
        )
        let generation = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "generation", path: path),
            path: path.appending(key: "generation"), role: GenerationIDRole.self
        )
        let operationID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "operationID", path: path),
            path: path.appending(key: "operationID"), role: OperationIDRole.self
        )
        var parentOperationID: OperationID?
        if let raw = ProtocolJSON.optional(object, "parentOperationID") {
            parentOperationID = try ProtocolJSON.opaqueID(
                raw, path: path.appending(key: "parentOperationID"),
                role: OperationIDRole.self
            )
        }
        let remainingBudgetMs = try ProtocolJSON.integer(
            try ProtocolJSON.require(object, "remainingBudgetMs", path: path),
            path: path.appending(key: "remainingBudgetMs"),
            minimum: 0, maximum: ProtocolDeadlines.maxTotalBudgetMs
        )
        self.init(
            sessionID: sessionID, generation: generation, operationID: operationID,
            parentOperationID: parentOperationID, remainingBudgetMs: remainingBudgetMs
        )
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "sessionID": .string(sessionID.rawValue),
            "generation": .string(generation.rawValue),
            "operationID": .string(operationID.rawValue),
            "remainingBudgetMs": .number(.int(remainingBudgetMs))
        ]
        if let parentOperationID {
            object["parentOperationID"] = .string(parentOperationID.rawValue)
        }
        return .object(object)
    }
}

/// 宿主为流式调用分配的流描述：插件不能自行声明任意流。
public struct StreamDescriptor: ProtocolDTO {
    /// 流标识。
    public let streamID: StreamID
    /// 媒体类型（如 "text/plain"）。
    public let mediaType: String

    public init(streamID: StreamID, mediaType: String) {
        self.streamID = streamID
        self.mediaType = mediaType
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(
            object, allowed: ["streamID", "mediaType"], path: path
        )
        let streamID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "streamID", path: path),
            path: path.appending(key: "streamID"), role: StreamIDRole.self
        )
        let mediaType = try ProtocolJSON.mediaType(
            try ProtocolJSON.require(object, "mediaType", path: path),
            path: path.appending(key: "mediaType")
        )
        self.init(streamID: streamID, mediaType: mediaType)
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "streamID": .string(streamID.rawValue),
            "mediaType": .string(mediaType)
        ])
    }
}

/// 结果中的流交付摘要：所有正文确认后才能提交成功。
public struct StreamDeliverySummary: ProtocolDTO {
    /// 流标识。
    public let streamID: StreamID
    /// 该流已交付的最大序号（≥ 1）。
    public let lastSeq: Int64

    public init(streamID: StreamID, lastSeq: Int64) {
        self.streamID = streamID
        self.lastSeq = lastSeq
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(
            object, allowed: ["streamID", "lastSeq"], path: path
        )
        let streamID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "streamID", path: path),
            path: path.appending(key: "streamID"), role: StreamIDRole.self
        )
        let lastSeq = try ProtocolJSON.integer(
            try ProtocolJSON.require(object, "lastSeq", path: path),
            path: path.appending(key: "lastSeq"), minimum: 1
        )
        self.init(streamID: streamID, lastSeq: lastSeq)
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "streamID": .string(streamID.rawValue),
            "lastSeq": .number(.int(lastSeq))
        ])
    }
}

/// command.execute 与 service.invoke 共用的成功结果封装。
/// 已知成功但附带非致命问题用 warnings 表达；诊断消息不携带
/// 堆栈、私有路径、正文或密钥（第 12 节）。
public struct InvocationResult: ProtocolDTO {
    /// 单条警告的码点上限（诊断性文本的防御性上限）。
    static let warningMaxCodePoints = 256
    /// 警告条数上限（防御性上限）。
    static let warningMaxCount = 16

    /// 操作标识（与请求上下文一致）。
    public let operationID: OperationID
    /// 已通过输出 schema 校验前的原始业务输出。
    public let output: JSONValue
    /// 每个流的 lastSeq 摘要；普通调用为空数组。
    public let streams: [StreamDeliverySummary]
    /// 非致命警告（可缺省）。
    public let warnings: [String]?

    public init(
        operationID: OperationID, output: JSONValue,
        streams: [StreamDeliverySummary], warnings: [String]? = nil
    ) {
        self.operationID = operationID
        self.output = output
        self.streams = streams
        self.warnings = warnings
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try ProtocolJSON.rejectUnknown(
            object,
            allowed: ["operationID", "output", "streams", "warnings"],
            path: path
        )
        let operationID = try ProtocolJSON.opaqueID(
            try ProtocolJSON.require(object, "operationID", path: path),
            path: path.appending(key: "operationID"), role: OperationIDRole.self
        )
        let output = try ProtocolJSON.require(object, "output", path: path)
        let streams = try Self.decodeStreams(
            try ProtocolJSON.require(object, "streams", path: path),
            path: path.appending(key: "streams")
        )
        var warnings: [String]?
        if let raw = ProtocolJSON.optional(object, "warnings") {
            warnings = try Self.decodeWarnings(raw, path: path.appending(key: "warnings"))
        }
        self.init(operationID: operationID, output: output, streams: streams, warnings: warnings)
    }

    private static func decodeStreams(_ json: JSONValue, path: JSONPath) throws -> [StreamDeliverySummary] {
        guard case .array(let elements) = json else {
            throw ProtocolDecodeError(path: path, message: "streams 必须为数组")
        }
        return try elements.enumerated().map { index, element in
            try StreamDeliverySummary(json: element, path: path.appending(index: index))
        }
    }

    private static func decodeWarnings(_ json: JSONValue, path: JSONPath) throws -> [String] {
        guard case .array(let elements) = json else {
            throw ProtocolDecodeError(path: path, message: "warnings 必须为字符串数组")
        }
        guard elements.count <= warningMaxCount else {
            throw ProtocolDecodeError(
                path: path, message: "warnings 条数 \(elements.count) 超过上限 \(warningMaxCount)"
            )
        }
        return try elements.enumerated().map { index, element in
            try ProtocolJSON.string(
                element, path: path.appending(index: index),
                maxCodePoints: warningMaxCodePoints
            )
        }
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "operationID": .string(operationID.rawValue),
            "output": output,
            "streams": .array(streams.map(\.jsonRepresentation))
        ]
        if let warnings {
            object["warnings"] = .array(warnings.map { .string($0) })
        }
        return .object(object)
    }
}
