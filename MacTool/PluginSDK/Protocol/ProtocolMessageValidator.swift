//
// ProtocolMessageValidator.swift
// MacTool 插件平台 · PluginSDK 模块 · Protocol
//
// 统一协议消息校验入口（docs/plugin-sdk-protocol.md 第 2.1、8.1、14 节）：
// - 先按方法查表执行 Schema 校验（结构与类型，未知字段按
//   控制/业务类别区分处理）；
// - 再解码为强类型 DTO，完成 Schema 子集无法表达的字节级配额、
//   Base64/SHA-256 格式、安全整数与跨字段一致性校验；
// - 校验失败分别以 ProtocolSchemaError / ProtocolDecodeError 抛出。
//

import CoreTypes
import Foundation

/// Schema 校验失败集合：方法、部位与全部失败项。
public struct ProtocolSchemaError: Error, Equatable, Sendable, CustomStringConvertible {
    /// 方法。
    public let method: ProtocolMethod
    /// 消息部位。
    public let part: ProtocolMessagePart
    /// Schema 校验失败项（带 JSON Path）。
    public let failures: [JSONSchemaValidationFailure]

    public init(
        method: ProtocolMethod, part: ProtocolMessagePart,
        failures: [JSONSchemaValidationFailure]
    ) {
        self.method = method
        self.part = part
        self.failures = failures
    }

    public var description: String {
        let detail = failures.map(\.description).joined(separator: "; ")
        return "\(method.rawValue) \(part == .params ? "params" : "result") 校验失败：\(detail)"
    }
}

/// 协议消息校验器：Schema 查表 + 强类型解码的统一入口。
public enum ProtocolMessageValidator {
    /// 校验参数（请求与通知共用；通知先确认方法允许通知形态）。
    public static func validateParams(
        method: ProtocolMethod, params: JSONValue
    ) throws {
        guard let schema = try ProtocolSchemas.schema(for: method, part: .params) else {
            throw ProtocolDecodeError(
                path: .root, message: "\(method.rawValue) 没有参数 schema"
            )
        }
        try validate(schema: schema, method: method, part: .params, value: params)
        try decodeParams(method: method, value: params)
    }

    /// 校验成功结果；通知没有结果，误用直接拒绝。
    public static func validateResult(
        method: ProtocolMethod, result: JSONValue
    ) throws {
        guard !method.isNotification else {
            throw ProtocolDecodeError(
                path: .root, message: "\(method.rawValue) 是通知，没有响应结果"
            )
        }
        guard let schema = try ProtocolSchemas.schema(for: method, part: .result) else {
            throw ProtocolDecodeError(
                path: .root, message: "\(method.rawValue) 没有结果 schema"
            )
        }
        try validate(schema: schema, method: method, part: .result, value: result)
        try decodeResult(method: method, value: result)
    }

    private static func validate(
        schema: JSONSchema, method: ProtocolMethod,
        part: ProtocolMessagePart, value: JSONValue
    ) throws {
        let failures = schema.validate(value)
        guard failures.isEmpty else {
            throw ProtocolSchemaError(method: method, part: part, failures: failures)
        }
    }

    // MARK: 强类型解码（逐方法查表）

    private static func decodeParams(method: ProtocolMethod, value: JSONValue) throws {
        switch method {
        case .pluginInitialize: _ = try InitializeParams(json: value, path: .root)
        case .pluginActivate: _ = try ActivateParams(json: value, path: .root)
        case .pluginDeactivate: _ = try DeactivateParams(json: value, path: .root)
        case .pluginHealth: _ = try HealthParams(json: value, path: .root)
        case .commandExecute: _ = try CommandExecuteParams(json: value, path: .root)
        case .serviceInvoke: _ = try ServiceInvokeParams(json: value, path: .root)
        case .capabilityRequest: _ = try CapabilityRequestParams(json: value, path: .root)
        case .taskCancel: _ = try TaskCancelParams(json: value, path: .root)
        case .taskProgress: _ = try TaskProgressParams(json: value, path: .root)
        case .streamAppend: _ = try StreamAppendParams(json: value, path: .root)
        case .resourceCreate: _ = try ResourceCreateParams(json: value, path: .root)
        case .resourceRead: _ = try ResourceReadParams(json: value, path: .root)
        case .resourceWrite: _ = try ResourceWriteParams(json: value, path: .root)
        case .resourceSeal: _ = try ResourceSealParams(json: value, path: .root)
        case .resourceRetain: _ = try ResourceRetainParams(json: value, path: .root)
        case .resourceRelease: _ = try ResourceReleaseParams(json: value, path: .root)
        case .settingsSnapshot: _ = try SettingsSnapshotParams(json: value, path: .root)
        case .settingsUpdate: _ = try SettingsUpdateParams(json: value, path: .root)
        }
    }

    private static func decodeResult(method: ProtocolMethod, value: JSONValue) throws {
        switch method {
        case .pluginInitialize: _ = try InitializeResult(json: value, path: .root)
        case .pluginActivate: _ = try ActivateResult(json: value, path: .root)
        case .pluginDeactivate: _ = try DeactivateResult(json: value, path: .root)
        case .pluginHealth: _ = try HealthResult(json: value, path: .root)
        case .commandExecute, .serviceInvoke: _ = try InvocationResult(json: value, path: .root)
        case .capabilityRequest: _ = try CapabilityRequestResult(json: value, path: .root)
        case .taskCancel: _ = try TaskCancelResult(json: value, path: .root)
        case .taskProgress:
            throw ProtocolDecodeError(
                path: .root, message: "task.progress 是通知，没有响应结果"
            )
        case .streamAppend: _ = try StreamAppendResult(json: value, path: .root)
        case .resourceCreate: _ = try ResourceCreateResult(json: value, path: .root)
        case .resourceRead: _ = try ResourceReadResult(json: value, path: .root)
        case .resourceWrite: _ = try ResourceWriteResult(json: value, path: .root)
        case .resourceSeal: _ = try ResourceSealResult(json: value, path: .root)
        case .resourceRetain: _ = try ResourceRetainResult(json: value, path: .root)
        case .resourceRelease: _ = try ResourceReleaseResult(json: value, path: .root)
        case .settingsSnapshot: _ = try SettingsSnapshotResult(json: value, path: .root)
        case .settingsUpdate: _ = try SettingsUpdateResult(json: value, path: .root)
        }
    }
}
