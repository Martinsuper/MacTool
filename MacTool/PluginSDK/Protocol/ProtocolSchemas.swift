//
// ProtocolSchemas.swift
// MacTool 插件平台 · PluginSDK 模块 · Protocol
//
// 协议方法机器可读 Schema（docs/plugin-sdk-protocol.md 第 2.1、8.1 节）：
// - 使用 CoreTypes 的受限 JSON Schema 2020-12 子集表达每个方法的
//   请求/通知参数与结果结构；
// - 业务方法（command/service/capability/stream/resource/settings）
//   的对象 schema 一律 additionalProperties: false，未知字段拒绝；
//   控制方法（生命周期、健康、取消、进度）按第 2.1、14 节兼容规则
//   容忍新增可选字段（不设 additionalProperties: false）；
// - 字节级配额（流块 32 KiB UTF-8、资源块 256 KiB）与 Base64/SHA-256
//   内容校验由 DTO 解码承担，schema 只表达码点长度与正则格式。
//

import CoreTypes
import Foundation

/// 消息部位：参数（请求与通知共用）或结果。
public enum ProtocolMessagePart: Sendable, Hashable {
    case params
    case result
}

/// 冻结的协议方法 Schema 注册表。
public enum ProtocolSchemas {
    /// 查询方法的参数/通知 schema（全部方法均有）。
    public static func paramsSchema(for method: ProtocolMethod) throws -> JSONSchema {
        guard let entry = registry[method] else {
            throw ProtocolDecodeError(path: .root, message: "未知协议方法 \(method.rawValue)")
        }
        return try JSONSchema.parse(entry.params)
    }

    /// 查询方法的结果 schema；通知没有结果（返回 nil）。
    public static func resultSchema(for method: ProtocolMethod) throws -> JSONSchema? {
        guard let entry = registry[method] else {
            throw ProtocolDecodeError(path: .root, message: "未知协议方法 \(method.rawValue)")
        }
        guard let json = entry.result else { return nil }
        return try JSONSchema.parse(json)
    }

    /// 统一查表入口；通知查询 result 返回 nil。
    public static func schema(
        for method: ProtocolMethod, part: ProtocolMessagePart
    ) throws -> JSONSchema? {
        switch part {
        case .params: return try paramsSchema(for: method)
        case .result: return try resultSchema(for: method)
        }
    }

    // MARK: 注册表

    private static let registry: [ProtocolMethod: (params: JSONValue, result: JSONValue?)] = [
        .pluginInitialize: (SchemaBuilder.lifecycle(InitializeSchema.params), InitializeSchema.result),
        .pluginActivate: (SchemaBuilder.lifecycle(ActivateSchema.params), ActivateSchema.result),
        .pluginDeactivate: (SchemaBuilder.lifecycle(DeactivateSchema.params), DeactivateSchema.result),
        .pluginHealth: (SchemaBuilder.lifecycle(HealthSchema.params), HealthSchema.result),
        .commandExecute: (SchemaBuilder.strict(CommandSchema.params), SchemaBuilder.strict(CommandSchema.result)),
        .serviceInvoke: (SchemaBuilder.strict(ServiceSchema.params), SchemaBuilder.strict(CommandSchema.result)),
        .capabilityRequest: (SchemaBuilder.strict(CapabilitySchema.params), SchemaBuilder.strict(CapabilitySchema.result)),
        .taskCancel: (SchemaBuilder.lifecycle(CancelSchema.params), SchemaBuilder.lifecycle(CancelSchema.result)),
        .taskProgress: (SchemaBuilder.lifecycle(ProgressSchema.params), nil),
        .streamAppend: (SchemaBuilder.strict(StreamSchema.params), SchemaBuilder.strict(StreamSchema.result)),
        .resourceCreate: (SchemaBuilder.strict(ResourceCreateSchema.params), SchemaBuilder.strict(ResourceCreateSchema.result)),
        .resourceRead: (SchemaBuilder.strict(ResourceReadSchema.params), SchemaBuilder.strict(ResourceReadSchema.result)),
        .resourceWrite: (SchemaBuilder.strict(ResourceWriteSchema.params), SchemaBuilder.strict(ResourceWriteSchema.result)),
        .resourceSeal: (SchemaBuilder.strict(ResourceSealSchema.params), SchemaBuilder.strict(ResourceSealSchema.result)),
        .resourceRetain: (SchemaBuilder.strict(ResourceRetainSchema.params), SchemaBuilder.strict(ResourceRetainSchema.result)),
        .resourceRelease: (SchemaBuilder.strict(ResourceReleaseSchema.params), SchemaBuilder.strict(ResourceReleaseSchema.result)),
        .settingsSnapshot: (SchemaBuilder.strict(SettingsSnapshotSchema.params), SchemaBuilder.strict(SettingsSnapshotSchema.result)),
        .settingsUpdate: (SchemaBuilder.strict(SettingsUpdateSchema.params), SchemaBuilder.strict(SettingsUpdateSchema.result))
    ]

    // MARK: Schema 构建辅助

    /// 紧凑构建受限 Schema 的 JSONValue 字面量。
    enum SchemaBuilder {
        static func object(_ fields: [(String, JSONValue)]) -> JSONValue {
            .object(Dictionary(uniqueKeysWithValues: fields))
        }

        static func array(_ items: [JSONValue]) -> JSONValue {
            .array(items)
        }

        static func string(_ value: String) -> JSONValue {
            .string(value)
        }

        static func int(_ value: Int) -> JSONValue {
            .number(.int(Int64(value)))
        }

        static func bool(_ value: Bool) -> JSONValue {
            .bool(value)
        }

        /// 对象 schema；strict 为业务消息（拒绝未知字段）。
        static func objectSchema(
            required keys: [String] = [],
            properties: [(String, JSONValue)] = [],
            strict: Bool
        ) -> JSONValue {
            var fields: [(String, JSONValue)] = [("type", string("object"))]
            if !keys.isEmpty {
                fields.append(("required", array(keys.map { string($0) })))
            }
            if !properties.isEmpty {
                fields.append(("properties", object(properties)))
            }
            if strict {
                fields.append(("additionalProperties", bool(false)))
            }
            return object(fields)
        }

        /// 控制消息形态（容忍新增可选字段）。
        static func lifecycle(_ schema: JSONValue) -> JSONValue {
            schema
        }

        /// 业务消息形态（拒绝未知字段）。
        static func strict(_ schema: JSONValue) -> JSONValue {
            schema
        }

        static func stringSchema(minLength: Int = 1, maxLength: Int) -> JSONValue {
            object([
                ("type", string("string")),
                ("minLength", int(minLength)),
                ("maxLength", int(maxLength))
            ])
        }

        static func integerSchema(minimum: Int, maximum: Int? = nil) -> JSONValue {
            var fields: [(String, JSONValue)] = [("type", string("integer")), ("minimum", int(minimum))]
            if let maximum { fields.append(("maximum", int(maximum))) }
            return object(fields)
        }

        /// 0...1 有限数字（fraction）。
        static var fractionSchema: JSONValue {
            object([
                ("type", string("number")),
                ("minimum", .number(.double(0))),
                ("maximum", .number(.double(1)))
            ])
        }

        static func enumSchema(_ values: [String]) -> JSONValue {
            object([
                ("type", string("string")),
                ("enum", array(values.map { string($0) }))
            ])
        }

        static func booleanSchema() -> JSONValue {
            object([("type", string("boolean"))])
        }

        /// 任意 JSONValue（业务输入/输出）。
        static var anySchema: JSONValue {
            object([])
        }

        static func arrayOf(
            _ items: JSONValue, minItems: Int? = nil, maxItems: Int? = nil,
            uniqueItems: Bool = false
        ) -> JSONValue {
            var fields: [(String, JSONValue)] = [("type", string("array")), ("items", items)]
            if let minItems { fields.append(("minItems", int(minItems))) }
            if let maxItems { fields.append(("maxItems", int(maxItems))) }
            if uniqueItems { fields.append(("uniqueItems", bool(true))) }
            return object(fields)
        }

        /// 不透明 ID（宿主生成令牌）。
        static var opaqueIDSchema: JSONValue {
            stringSchema(maxLength: 256)
        }

        /// 命名空间 ID（ASCII 小写点分段）。
        static var namespacedIDSchema: JSONValue {
            stringSchema(maxLength: 128)
        }

        /// SHA-256：64 位小写十六进制。
        static var sha256Schema: JSONValue {
            object([
                ("type", string("string")),
                ("minLength", int(64)),
                ("maxLength", int(64)),
                ("pattern", string("^[0-9a-f]{64}$"))
            ])
        }

        /// Base64：仅限字符串类型；字符集与字节配额由 DTO 解码严格校验
        /// （受限子集的 pattern 有界匹配无法承载 256 KiB 长度）。
        static var base64Schema: JSONValue {
            object([("type", string("string"))])
        }

        /// 媒体类型。
        static var mediaTypeSchema: JSONValue {
            object([
                ("type", string("string")),
                ("minLength", int(1)),
                ("maxLength", int(128))
            ])
        }
    }
}

// MARK: - 公共子 Schema

private enum CommonSchema {
    /// 操作上下文（生命周期与业务消息共用；容忍新增可选字段）。
    static var context: JSONValue {
        ProtocolSchemas.SchemaBuilder.objectSchema(
            required: ["sessionID", "generation", "operationID", "remainingBudgetMs"],
            properties: [
                ("sessionID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
                ("generation", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
                ("operationID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
                ("parentOperationID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
                (
                    "remainingBudgetMs",
                    ProtocolSchemas.SchemaBuilder.integerSchema(
                        minimum: 0, maximum: Int(ProtocolDeadlines.maxTotalBudgetMs)
                    )
                )
            ],
            strict: false
        )
    }

    /// 流描述（宿主已分配）。
    static var streamDescriptor: JSONValue {
        ProtocolSchemas.SchemaBuilder.objectSchema(
            required: ["streamID", "mediaType"],
            properties: [
                ("streamID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
                ("mediaType", ProtocolSchemas.SchemaBuilder.mediaTypeSchema)
            ],
            strict: true
        )
    }

    /// 流交付摘要（结果侧）。
    static var streamSummary: JSONValue {
        ProtocolSchemas.SchemaBuilder.objectSchema(
            required: ["streamID", "lastSeq"],
            properties: [
                ("streamID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
                ("lastSeq", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 1))
            ],
            strict: true
        )
    }

    /// 命令/服务共用结果封装。
    static var invocationResult: JSONValue {
        ProtocolSchemas.SchemaBuilder.objectSchema(
            required: ["operationID", "output", "streams"],
            properties: [
                ("operationID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
                ("output", ProtocolSchemas.SchemaBuilder.anySchema),
                ("streams", ProtocolSchemas.SchemaBuilder.arrayOf(streamSummary, maxItems: 64)),
                (
                    "warnings",
                    ProtocolSchemas.SchemaBuilder.arrayOf(
                        ProtocolSchemas.SchemaBuilder.stringSchema(maxLength: 256), maxItems: 16
                    )
                )
            ],
            strict: true
        )
    }
}

// MARK: - 各方法 Schema

private enum InitializeSchema {
    static let params = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: [
            "pluginID", "sessionID", "protocolVersions", "hostAPI",
            "requiredFeatures", "limits"
        ],
        properties: [
            ("pluginID", ProtocolSchemas.SchemaBuilder.namespacedIDSchema),
            ("sessionID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            (
                "protocolVersions",
                ProtocolSchemas.SchemaBuilder.arrayOf(
                    ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 1),
                    minItems: 1, maxItems: 16, uniqueItems: true
                )
            ),
            ("hostAPI", ProtocolSchemas.SchemaBuilder.stringSchema(maxLength: 64)),
            (
                "requiredFeatures",
                ProtocolSchemas.SchemaBuilder.arrayOf(
                    ProtocolSchemas.SchemaBuilder.stringSchema(maxLength: 64),
                    maxItems: 64, uniqueItems: true
                )
            ),
            (
                "optionalFeatures",
                ProtocolSchemas.SchemaBuilder.arrayOf(
                    ProtocolSchemas.SchemaBuilder.stringSchema(maxLength: 64),
                    maxItems: 64, uniqueItems: true
                )
            ),
            ("limits", NegotiationSchema.limits)
        ],
        strict: false
    )

    static let result = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: [
            "pluginID", "pluginVersion", "protocolVersion", "features",
            "limits", "serviceContracts"
        ],
        properties: [
            ("pluginID", ProtocolSchemas.SchemaBuilder.namespacedIDSchema),
            ("pluginVersion", ProtocolSchemas.SchemaBuilder.stringSchema(maxLength: 64)),
            ("protocolVersion", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 1)),
            (
                "features",
                ProtocolSchemas.SchemaBuilder.arrayOf(
                    ProtocolSchemas.SchemaBuilder.stringSchema(maxLength: 64),
                    maxItems: 64, uniqueItems: true
                )
            ),
            ("limits", NegotiationSchema.limits),
            (
                "serviceContracts",
                ProtocolSchemas.SchemaBuilder.arrayOf(
                    ProtocolSchemas.SchemaBuilder.objectSchema(strict: false), maxItems: 64
                )
            )
        ],
        strict: false
    )
}

private enum NegotiationSchema {
    static let limits = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: [
            "maxFrameBytes", "maxChunkBytes", "maxResourceReadsInFlight", "maxRequestsInFlight"
        ],
        properties: [
            ("maxFrameBytes", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 1)),
            ("maxChunkBytes", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 1)),
            ("maxResourceReadsInFlight", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 1)),
            ("maxRequestsInFlight", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 1))
        ],
        strict: false
    )
}

private enum ActivateSchema {
    static let params = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["sessionID", "generation", "grantedCapabilities"],
        properties: [
            ("sessionID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("generation", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            (
                "grantedCapabilities",
                ProtocolSchemas.SchemaBuilder.arrayOf(
                    ProtocolSchemas.SchemaBuilder.objectSchema(strict: false), maxItems: 64
                )
            )
        ],
        strict: false
    )

    static let result = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["generation", "commandIDs", "providerIDs"],
        properties: [
            ("generation", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            (
                "commandIDs",
                ProtocolSchemas.SchemaBuilder.arrayOf(
                    ProtocolSchemas.SchemaBuilder.namespacedIDSchema, maxItems: 256, uniqueItems: true
                )
            ),
            (
                "providerIDs",
                ProtocolSchemas.SchemaBuilder.arrayOf(
                    ProtocolSchemas.SchemaBuilder.namespacedIDSchema, maxItems: 256, uniqueItems: true
                )
            )
        ],
        strict: false
    )
}

private enum DeactivateSchema {
    static var residual: JSONValue {
        ProtocolSchemas.SchemaBuilder.objectSchema(
            required: ["kind", "count"],
            properties: [
                ("kind", ProtocolSchemas.SchemaBuilder.stringSchema(maxLength: 64)),
                ("count", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 1))
            ],
            strict: false
        )
    }

    static let params = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["sessionID", "generation", "reason"],
        properties: [
            ("sessionID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("generation", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("reason", ProtocolSchemas.SchemaBuilder.enumSchema(DeactivationReason.allCases.map(\.rawValue)))
        ],
        strict: false
    )

    static let result = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["generation", "released", "residuals"],
        properties: [
            ("generation", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("released", ProtocolSchemas.SchemaBuilder.booleanSchema()),
            ("residuals", ProtocolSchemas.SchemaBuilder.arrayOf(residual, maxItems: 64))
        ],
        strict: false
    )
}

private enum HealthSchema {
    static let params = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["sessionID"],
        properties: [("sessionID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema)],
        strict: false
    )

    static let result = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["state"],
        properties: [
            ("state", ProtocolSchemas.SchemaBuilder.enumSchema(HealthState.allCases.map(\.rawValue))),
            ("generation", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("activeOperations", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 0)),
            ("resourceCount", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 0))
        ],
        strict: false
    )
}

private enum CommandSchema {
    static let params = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["context", "commandID", "input"],
        properties: [
            ("context", CommonSchema.context),
            ("commandID", ProtocolSchemas.SchemaBuilder.namespacedIDSchema),
            ("input", ProtocolSchemas.SchemaBuilder.anySchema),
            ("streams", ProtocolSchemas.SchemaBuilder.arrayOf(CommonSchema.streamDescriptor, maxItems: 64))
        ],
        strict: true
    )

    static let result = CommonSchema.invocationResult
}

private enum ServiceSchema {
    static let params = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: [
            "context", "providerID", "configurationID", "contractID",
            "contractVersion", "methodID", "input"
        ],
        properties: [
            ("context", CommonSchema.context),
            ("providerID", ProtocolSchemas.SchemaBuilder.namespacedIDSchema),
            ("configurationID", ProtocolSchemas.SchemaBuilder.stringSchema(maxLength: 128)),
            ("contractID", ProtocolSchemas.SchemaBuilder.namespacedIDSchema),
            ("contractVersion", ProtocolSchemas.SchemaBuilder.stringSchema(maxLength: 64)),
            ("methodID", ProtocolSchemas.SchemaBuilder.namespacedIDSchema),
            ("input", ProtocolSchemas.SchemaBuilder.anySchema),
            ("streams", ProtocolSchemas.SchemaBuilder.arrayOf(CommonSchema.streamDescriptor, maxItems: 64))
        ],
        strict: true
    )
}

private enum CapabilitySchema {
    static let params = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["context", "capabilityID", "input"],
        properties: [
            ("context", CommonSchema.context),
            ("capabilityID", ProtocolSchemas.SchemaBuilder.namespacedIDSchema),
            ("input", ProtocolSchemas.SchemaBuilder.anySchema)
        ],
        strict: true
    )

    static let result = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["operationID", "output"],
        properties: [
            ("operationID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("output", ProtocolSchemas.SchemaBuilder.anySchema)
        ],
        strict: true
    )
}

private enum CancelSchema {
    static let params = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["context", "reason"],
        properties: [
            ("context", CommonSchema.context),
            ("reason", ProtocolSchemas.SchemaBuilder.stringSchema(maxLength: 128))
        ],
        strict: false
    )

    static let result = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["operationID", "ack"],
        properties: [
            ("operationID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("ack", ProtocolSchemas.SchemaBuilder.enumSchema(CancellationAck.allCases.map(\.rawValue)))
        ],
        strict: false
    )
}

private enum ProgressSchema {
    static let params = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["context"],
        properties: [
            ("context", CommonSchema.context),
            ("fraction", ProtocolSchemas.SchemaBuilder.fractionSchema),
            (
                "message",
                ProtocolSchemas.SchemaBuilder.stringSchema(
                    maxLength: ProtocolQuotas.progressMessageMaxCodePoints
                )
            )
        ],
        strict: false
    )
}

private enum StreamSchema {
    static let params = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["context", "streamID", "seq", "text"],
        properties: [
            ("context", CommonSchema.context),
            ("streamID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("seq", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 1)),
            ("text", ProtocolSchemas.SchemaBuilder.stringSchema(maxLength: 32_768))
        ],
        strict: true
    )

    static let result = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["operationID", "streamID", "ackSeq"],
        properties: [
            ("operationID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("streamID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("ackSeq", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 1))
        ],
        strict: true
    )
}

private enum ResourceCreateSchema {
    static let params = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["context", "purpose", "media", "expectedByteLength"],
        properties: [
            ("context", CommonSchema.context),
            ("purpose", ProtocolSchemas.SchemaBuilder.stringSchema(maxLength: 128)),
            ("media", MediaSchema.metadata),
            ("expectedByteLength", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 0))
        ],
        strict: true
    )

    static let result = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["resourceID", "leaseID", "access"],
        properties: [
            ("resourceID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("leaseID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("access", ProtocolSchemas.SchemaBuilder.enumSchema(ResourceAccessMode.allCases.map(\.rawValue))),
            ("byteLength", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 0)),
            ("expiresInMs", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 0))
        ],
        strict: true
    )
}

private enum MediaSchema {
    static var imageMetadata: JSONValue {
        ProtocolSchemas.SchemaBuilder.objectSchema(
            required: ["width", "height", "orientation"],
            properties: [
                ("width", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 1)),
                ("height", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 1)),
                (
                    "orientation",
                    ProtocolSchemas.SchemaBuilder.enumSchema(ResourceOrientation.allCases.map(\.rawValue))
                ),
                ("colorSpace", ProtocolSchemas.SchemaBuilder.stringSchema(maxLength: 32)),
                ("bitDepth", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 1, maximum: 64))
            ],
            strict: true
        )
    }

    static var metadata: JSONValue {
        ProtocolSchemas.SchemaBuilder.objectSchema(
            required: ["mediaType"],
            properties: [
                ("mediaType", ProtocolSchemas.SchemaBuilder.mediaTypeSchema),
                ("image", imageMetadata)
            ],
            strict: true
        )
    }
}

private enum ResourceReadSchema {
    static let params = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["context", "resourceID", "leaseID", "offset", "length"],
        properties: [
            ("context", CommonSchema.context),
            ("resourceID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("leaseID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("offset", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 0)),
            (
                "length",
                ProtocolSchemas.SchemaBuilder.integerSchema(
                    minimum: 1, maximum: ProtocolQuotas.maxChunkBytes
                )
            )
        ],
        strict: true
    )

    static let result = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["dataBase64", "actualLength", "sha256", "isFinal"],
        properties: [
            ("dataBase64", ProtocolSchemas.SchemaBuilder.base64Schema),
            ("actualLength", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 0)),
            ("sha256", ProtocolSchemas.SchemaBuilder.sha256Schema),
            ("isFinal", ProtocolSchemas.SchemaBuilder.booleanSchema())
        ],
        strict: true
    )
}

private enum ResourceWriteSchema {
    static let params = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["context", "resourceID", "leaseID", "offset", "dataBase64", "sha256"],
        properties: [
            ("context", CommonSchema.context),
            ("resourceID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("leaseID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("offset", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 0)),
            ("dataBase64", ProtocolSchemas.SchemaBuilder.base64Schema),
            ("sha256", ProtocolSchemas.SchemaBuilder.sha256Schema)
        ],
        strict: true
    )

    static let result = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["committedOffset"],
        properties: [("committedOffset", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 0))],
        strict: true
    )
}

private enum ResourceSealSchema {
    static let params = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["context", "resourceID", "leaseID", "totalByteLength", "sha256"],
        properties: [
            ("context", CommonSchema.context),
            ("resourceID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("leaseID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("totalByteLength", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 0)),
            ("sha256", ProtocolSchemas.SchemaBuilder.sha256Schema)
        ],
        strict: true
    )

    static let result = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["resourceID", "byteLength", "sha256"],
        properties: [
            ("resourceID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("byteLength", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 0)),
            ("sha256", ProtocolSchemas.SchemaBuilder.sha256Schema)
        ],
        strict: true
    )
}

private enum ResourceRetainSchema {
    static let params = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["context", "resourceID", "leaseID", "purpose", "requestedDurationMs"],
        properties: [
            ("context", CommonSchema.context),
            ("resourceID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("leaseID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("purpose", ProtocolSchemas.SchemaBuilder.stringSchema(maxLength: 128)),
            ("requestedDurationMs", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 1))
        ],
        strict: true
    )

    static let result = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["newLeaseID"],
        properties: [
            ("newLeaseID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("expiresInMs", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 0))
        ],
        strict: true
    )
}

private enum ResourceReleaseSchema {
    static let params = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["context", "resourceID", "leaseID"],
        properties: [
            ("context", CommonSchema.context),
            ("resourceID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema),
            ("leaseID", ProtocolSchemas.SchemaBuilder.opaqueIDSchema)
        ],
        strict: true
    )

    static let result = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["released"],
        properties: [("released", ProtocolSchemas.SchemaBuilder.booleanSchema())],
        strict: true
    )
}

private enum SettingsSnapshotSchema {
    static let params = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["context", "route"],
        properties: [
            ("context", CommonSchema.context),
            ("route", ProtocolSchemas.SchemaBuilder.namespacedIDSchema)
        ],
        strict: true
    )

    static let result = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["revision", "values"],
        properties: [
            ("revision", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 0)),
            ("values", ProtocolSchemas.SchemaBuilder.objectSchema(strict: false))
        ],
        strict: true
    )
}

private enum SettingsUpdateSchema {
    static let params = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["context", "route", "expectedRevision", "values"],
        properties: [
            ("context", CommonSchema.context),
            ("route", ProtocolSchemas.SchemaBuilder.namespacedIDSchema),
            ("expectedRevision", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 0)),
            ("values", ProtocolSchemas.SchemaBuilder.objectSchema(strict: false))
        ],
        strict: true
    )

    static let result = ProtocolSchemas.SchemaBuilder.objectSchema(
        required: ["revision"],
        properties: [("revision", ProtocolSchemas.SchemaBuilder.integerSchema(minimum: 0))],
        strict: true
    )
}
