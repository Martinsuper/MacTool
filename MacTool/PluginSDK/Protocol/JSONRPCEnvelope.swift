//
// JSONRPCEnvelope.swift
// MacTool 插件平台 · PluginSDK 模块 · Protocol
//
// JSON-RPC 2.0 协议信封与错误模型（docs/plugin-sdk-protocol.md 第 6、12 节）：
// - 请求：jsonrpc 固定 "2.0"、id 为非空不透明字符串、method 禁止
//   "rpc." 保留前缀、params 必须为对象（不使用位置参数与批量请求）；
// - 响应：id 与请求相同，result 与 error 恰好出现一个，二者均缺或
//   同时存在都明确拒绝；
// - 通知：无 id、不返回响应，仅用于可丢弃的进度等；
// - 错误模型区分三层：JSON-RPC 标准错误码、平台保留错误
//   （PlatformErrorKind 1001–1009/1100–1101）与应用业务错误
//   （ApplicationErrorCode 非保留正整数），平台/应用错误必须携带
//   结构化 ErrorData，标准错误不得混用平台 ErrorData。
// - 解析先经 StrictJSON（重复键等在词法层拒绝），信封层容忍
//   新增可选字段（第 14 节控制消息兼容规则）。
//

import CoreTypes
import Foundation

// MARK: - 信封错误

/// 信封级校验失败（不含 StrictJSON 词法错误与 DTO 解码错误）。
public enum ProtocolEnvelopeError: Error, Equatable, Sendable, CustomStringConvertible {
    /// 消息不是 JSON 对象（含批量请求：1.0 禁止批量）。
    case notAnObject
    /// 缺少 jsonrpc 字段。
    case missingJSONRPCField
    /// jsonrpc 不是 "2.0"。
    case unsupportedJSONRPCVersion(String)
    /// 响应缺少 id。
    case missingID
    /// id 不是非空不透明字符串（含数字 id：RPC id 不转成 JSON 数字）。
    case invalidRequestID
    /// 缺少 method 字段。
    case missingMethod
    /// method 使用保留前缀 "rpc."。
    case reservedMethodPrefix
    /// 缺少 params 字段。
    case missingParams
    /// params 不是对象（含位置参数数组）。
    case paramsNotObject
    /// 响应同时携带 result 与 error。
    case resultAndErrorBothPresent
    /// 响应既无 result 也无 error。
    case resultAndErrorBothMissing
    /// 请求/通知携带响应字段（result/error）。
    case methodWithResponseFields
    /// 请求/通知携带 id 且同时携带响应字段之外的混用形态。
    case mixedMessageShape

    public var description: String {
        switch self {
        case .notAnObject: return "消息必须是 JSON 对象（禁止批量请求）"
        case .missingJSONRPCField: return "缺少 jsonrpc 字段"
        case .unsupportedJSONRPCVersion(let version): return "jsonrpc 必须为 \"2.0\"，实际 \"\(version)\""
        case .missingID: return "响应缺少 id"
        case .invalidRequestID: return "id 必须为非空不透明字符串，不允许数字或 null"
        case .missingMethod: return "缺少 method 字段"
        case .reservedMethodPrefix: return "method 禁止使用保留前缀 rpc."
        case .missingParams: return "缺少 params 字段"
        case .paramsNotObject: return "params 必须为对象（不使用位置参数）"
        case .resultAndErrorBothPresent: return "响应同时携带 result 与 error"
        case .resultAndErrorBothMissing: return "响应缺少 result 与 error"
        case .methodWithResponseFields: return "请求/通知不允许携带 result 或 error"
        case .mixedMessageShape: return "消息形态混用（method 与响应字段并存）"
        }
    }
}

// MARK: - 标准错误码

/// JSON-RPC 2.0 标准错误码（第 12 节：使用标准含义）。
public enum JSONRPCStandardCode: Int, CaseIterable, Sendable, Hashable {
    case parseError = -32700
    case invalidRequest = -32600
    case methodNotFound = -32601
    case invalidParams = -32602
    case internalError = -32603
}

// MARK: - 错误 code 三层区分

/// 协议错误 code：标准错误、平台保留错误与应用业务错误互斥。
public enum ProtocolErrorCode: Sendable, Hashable {
    case standard(JSONRPCStandardCode)
    /// 平台保留错误：kind 与保留 code 一一对应。
    case platform(PlatformErrorKind)
    /// 应用业务错误：非保留的正整数代码。
    case application(ApplicationErrorCode)

    /// 线上整型 code。
    public var rawValue: Int {
        switch self {
        case .standard(let code): return code.rawValue
        case .platform(let kind): return kind.reservedRPCCode
        case .application(let code): return code.value
        }
    }

    /// 由整型 code 分类；负数且非标准、0 及其他非法值返回 nil。
    public init?(rawValue: Int) {
        if let standard = JSONRPCStandardCode(rawValue: rawValue) {
            self = .standard(standard)
            return
        }
        if let kind = PlatformErrorKind(reservedRPCCode: rawValue) {
            self = .platform(kind)
            return
        }
        guard let application = try? ApplicationErrorCode(rawValue) else {
            return nil
        }
        self = .application(application)
    }
}

// MARK: - 结构化错误数据

/// 平台/应用错误的结构化数据（第 12 节）：
/// kind 与保留 code 对应，outcome/retry 表达副作用事实与重试建议，
/// details 按错误 schema 校验；消息不得携带堆栈、路径、正文或密钥。
public struct ErrorData: ProtocolDTO {
    /// 平台错误类别（与保留 RPC code 一一对应）。
    public let kind: PlatformErrorKind
    /// 关联操作标识（取消、期限等错误可关联原操作）。
    public let operationID: OperationID?
    /// 副作用事实：none / committed / unknown。
    public let outcome: SideEffectOutcome
    /// 重试建议：never / safe / afterUserAction。
    public let retry: RetryAdvice
    /// 按 schema 校验的附加细节。
    public let details: JSONValue?

    public init(
        kind: PlatformErrorKind,
        operationID: OperationID? = nil,
        outcome: SideEffectOutcome,
        retry: RetryAdvice,
        details: JSONValue? = nil
    ) {
        self.kind = kind
        self.operationID = operationID
        self.outcome = outcome
        self.retry = retry
        self.details = details
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        let kindRaw = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "kind", path: path),
            path: path.appending(key: "kind"), maxCodePoints: 64
        )
        guard let kind = PlatformErrorKind(rawValue: kindRaw) else {
            throw ProtocolDecodeError(
                path: path.appending(key: "kind"), message: "非法平台错误类别 \(kindRaw)"
            )
        }
        var operationID: OperationID?
        if let raw = ProtocolJSON.optional(object, "operationID") {
            operationID = try ProtocolJSON.opaqueID(
                raw, path: path.appending(key: "operationID"), role: OperationIDRole.self
            )
        }
        let outcome = try ProtocolJSON.enumCase(
            try ProtocolJSON.require(object, "outcome", path: path),
            path: path.appending(key: "outcome"), allowed: SideEffectOutcome.allCases
        )
        let retry = try ProtocolJSON.enumCase(
            try ProtocolJSON.require(object, "retry", path: path),
            path: path.appending(key: "retry"), allowed: RetryAdvice.allCases
        )
        self.kind = kind
        self.operationID = operationID
        self.outcome = outcome
        self.retry = retry
        self.details = ProtocolJSON.optional(object, "details")
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "kind": .string(kind.rawValue),
            "outcome": .string(outcome.rawValue),
            "retry": .string(retry.rawValue)
        ]
        if let operationID { object["operationID"] = .string(operationID.rawValue) }
        if let details { object["details"] = details }
        return .object(object)
    }
}

// MARK: - 错误对象

/// JSON-RPC error 成员：code 三层区分 + message + 可选 data。
public struct JSONRPCError: ProtocolDTO {
    /// 错误 code（标准 / 平台保留 / 应用业务）。
    public let code: ProtocolErrorCode
    /// 人类可读说明（不带堆栈、路径、正文与密钥）。
    public let message: String
    /// 原始 data：标准错误为诊断 JSON，平台/应用错误为 ErrorData 结构。
    public let data: JSONValue?
    /// 平台/应用错误的结构化数据；标准错误为 nil。
    public let errorData: ErrorData?

    public init(code: ProtocolErrorCode, message: String, data: JSONValue? = nil) throws {
        try Self.validate(code: code, data: data)
        self.code = code
        self.message = message
        self.data = data
        if let data, code.allowsStructuredErrorData, case .object = data {
            errorData = try? ErrorData(json: data, path: .root.appending(key: "data"))
        } else {
            errorData = nil
        }
    }

    /// 标准错误不允许混用结构化平台错误数据（data 不得含 kind 键）；
    /// 平台/应用错误必须携带结构化 ErrorData。
    static func validate(code: ProtocolErrorCode, data: JSONValue?) throws {
        switch code {
        case .standard:
            guard case .object(let object) = data else { return }
            if object["kind"] != nil {
                throw ProtocolDecodeError(
                    path: .root.appending(key: "data"),
                    message: "标准错误不允许混用平台错误数据（data 含 kind）"
                )
            }
        case .platform(let kind):
            let parsed = try ErrorData(
                json: try structuredData(data), path: .root.appending(key: "data")
            )
            guard parsed.kind == kind else {
                throw ProtocolDecodeError(
                    path: .root.appending(key: "data"),
                    message: "ErrorData.kind 与保留 code 不匹配（code \(kind.reservedRPCCode) 对应 \(kind.rawValue)）"
                )
            }
        case .application:
            let parsed = try ErrorData(
                json: try structuredData(data), path: .root.appending(key: "data")
            )
            guard parsed.kind == .businessFailure else {
                throw ProtocolDecodeError(
                    path: .root.appending(key: "data"),
                    message: "应用业务错误的 ErrorData.kind 必须为 businessFailure"
                )
            }
        }
    }

    private static func structuredData(_ data: JSONValue?) throws -> JSONValue {
        guard let data else {
            throw ProtocolDecodeError(
                path: .root.appending(key: "data"), message: "平台/应用错误必须携带结构化 ErrorData"
            )
        }
        return data
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        // code 允许标准负数与正整数；JSON-RPC 服务器保留区下限 -32768。
        let codeRaw = try ProtocolJSON.integer(
            try ProtocolJSON.require(object, "code", path: path),
            path: path.appending(key: "code"), minimum: -32_768
        )
        guard let code = ProtocolErrorCode(rawValue: Int(codeRaw)) else {
            throw ProtocolDecodeError(
                path: path.appending(key: "code"),
                message: "错误 code 非法：既非标准错误码，也非保留平台或应用 code"
            )
        }
        let message = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "message", path: path),
            path: path.appending(key: "message"), maxCodePoints: 512
        )
        let data = ProtocolJSON.optional(object, "data")
        try Self.validate(code: code, data: data)
        self.code = code
        self.message = message
        self.data = data
        if let data, code.allowsStructuredErrorData, case .object = data {
            errorData = try? ErrorData(json: data, path: path.appending(key: "data"))
        } else {
            errorData = nil
        }
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "code": .number(.int(Int64(code.rawValue))),
            "message": .string(message)
        ]
        if let data { object["data"] = data }
        return .object(object)
    }
}

extension ProtocolErrorCode {
    /// 平台与应用错误才允许携带结构化 ErrorData。
    var allowsStructuredErrorData: Bool {
        switch self {
        case .standard: return false
        case .platform, .application: return true
        }
    }
}

// MARK: - 请求

/// JSON-RPC 请求：id 非空不透明字符串、method 禁止 "rpc." 前缀、
/// params 必须为对象。
public struct JSONRPCRequest: ProtocolDTO {
    /// 1.0 协议固定的 jsonrpc 版本字符串。
    public static let jsonRPCVersion = "2.0"

    /// 请求标识：发起方各自递增且不复用（"h-1"/"p-1"）。
    public let id: RequestID
    /// 方法名（ProtocolMethod 目录内或协商扩展）。
    public let method: String
    /// 命名参数对象。
    public let params: JSONValue

    public init(id: RequestID, method: String, params: JSONValue) throws {
        try Self.validate(method: method, params: params)
        self.id = id
        self.method = method
        self.params = params
    }

    static func validate(method: String, params: JSONValue) throws {
        guard !method.isEmpty, method.unicodeScalars.count <= 128 else {
            throw ProtocolDecodeError(
                path: .root.appending(key: "method"), message: "method 必须为 1–128 码点的字符串"
            )
        }
        guard !method.hasPrefix("rpc.") else {
            throw ProtocolEnvelopeError.reservedMethodPrefix
        }
        guard case .object = params else {
            throw ProtocolEnvelopeError.paramsNotObject
        }
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try Self.validateJSONRPCField(object, path: path)
        // 请求同时携带 result/error 属于混用形态，明确拒绝。
        if object["result"] != nil || object["error"] != nil {
            throw ProtocolEnvelopeError.methodWithResponseFields
        }
        let idValue = try ProtocolJSON.require(object, "id", path: path)
        guard case .string(let idRaw) = idValue, !idRaw.isEmpty else {
            throw ProtocolEnvelopeError.invalidRequestID
        }
        let id: RequestID
        do {
            id = try RequestID(idRaw)
        } catch let error as IdentifierValidationError {
            throw ProtocolDecodeError(
                path: path.appending(key: "id"), message: "id 非法：\(error)"
            )
        }
        let method = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "method", path: path),
            path: path.appending(key: "method"), maxCodePoints: 128
        )
        // 先校验 method（含保留前缀），再校验 params 形态。
        try Self.validate(method: method, params: .object([:]))
        guard let paramsValue = ProtocolJSON.optional(object, "params") else {
            throw ProtocolEnvelopeError.missingParams
        }
        guard case .object = paramsValue else {
            throw ProtocolEnvelopeError.paramsNotObject
        }
        self.id = id
        self.method = method
        self.params = paramsValue
    }

    /// 三种形态共同的 jsonrpc 校验。
    static func validateJSONRPCField(_ object: [String: JSONValue], path: JSONPath) throws {
        guard let raw = object["jsonrpc"] else {
            throw ProtocolEnvelopeError.missingJSONRPCField
        }
        guard case .string(let version) = raw else {
            throw ProtocolEnvelopeError.unsupportedJSONRPCVersion("\(raw)")
        }
        guard version == Self.jsonRPCVersion else {
            throw ProtocolEnvelopeError.unsupportedJSONRPCVersion(version)
        }
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "jsonrpc": .string(Self.jsonRPCVersion),
            "id": .string(id.rawValue),
            "method": .string(method),
            "params": params
        ])
    }
}

// MARK: - 通知

/// JSON-RPC 通知：无 id、不返回响应；1.0 仅用于可丢弃的进度等。
public struct JSONRPCNotification: ProtocolDTO {
    /// 方法名。
    public let method: String
    /// 命名参数对象。
    public let params: JSONValue

    public init(method: String, params: JSONValue) throws {
        try JSONRPCRequest.validate(method: method, params: params)
        self.method = method
        self.params = params
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try JSONRPCRequest.validateJSONRPCField(object, path: path)
        guard object["id"] == nil else {
            // 有 id 即为请求；通知解码遇到 id 说明形态混用。
            throw ProtocolEnvelopeError.mixedMessageShape
        }
        if object["result"] != nil || object["error"] != nil {
            throw ProtocolEnvelopeError.methodWithResponseFields
        }
        let method = try ProtocolJSON.string(
            try ProtocolJSON.require(object, "method", path: path),
            path: path.appending(key: "method"), maxCodePoints: 128
        )
        try JSONRPCRequest.validate(method: method, params: .object([:]))
        guard let paramsValue = ProtocolJSON.optional(object, "params") else {
            throw ProtocolEnvelopeError.missingParams
        }
        guard case .object = paramsValue else {
            throw ProtocolEnvelopeError.paramsNotObject
        }
        self.method = method
        self.params = paramsValue
    }

    public var jsonRepresentation: JSONValue {
        .object([
            "jsonrpc": .string(JSONRPCRequest.jsonRPCVersion),
            "method": .string(method),
            "params": params
        ])
    }
}

// MARK: - 响应

/// JSON-RPC 响应：result 与 error 恰好出现一个；result 显式 null 合法。
public struct JSONRPCResponse: ProtocolDTO {
    /// 与对应请求相同的 id。
    public let id: RequestID
    /// 成功结果；存在性按原始键判断（显式 null 也是合法 result）。
    public let result: JSONValue?
    /// 失败错误。
    public let error: JSONRPCError?

    public init(id: RequestID, result: JSONValue?, error: JSONRPCError?) throws {
        switch (result, error) {
        case (.some, .some):
            throw ProtocolEnvelopeError.resultAndErrorBothPresent
        case (nil, nil):
            throw ProtocolEnvelopeError.resultAndErrorBothMissing
        default:
            break
        }
        self.id = id
        self.result = result
        self.error = error
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try JSONRPCRequest.validateJSONRPCField(object, path: path)
        guard object["method"] == nil else {
            throw ProtocolEnvelopeError.mixedMessageShape
        }
        let idValue = try ProtocolJSON.require(object, "id", path: path)
        guard case .string(let idRaw) = idValue, !idRaw.isEmpty else {
            throw ProtocolEnvelopeError.invalidRequestID
        }
        let id: RequestID
        do {
            id = try RequestID(idRaw)
        } catch let error as IdentifierValidationError {
            throw ProtocolDecodeError(
                path: path.appending(key: "id"), message: "id 非法：\(error)"
            )
        }
        let hasResult = object["result"] != nil
        let hasError = object["error"] != nil
        switch (hasResult, hasError) {
        case (true, true):
            throw ProtocolEnvelopeError.resultAndErrorBothPresent
        case (false, false):
            throw ProtocolEnvelopeError.resultAndErrorBothMissing
        default:
            break
        }
        let result = hasResult ? object["result"] : nil
        let error: JSONRPCError?
        if hasError {
            error = try JSONRPCError(
                json: ProtocolJSON.require(object, "error", path: path),
                path: path.appending(key: "error")
            )
        } else {
            error = nil
        }
        self.id = id
        self.result = result
        self.error = error
    }

    public var jsonRepresentation: JSONValue {
        var object: [String: JSONValue] = [
            "jsonrpc": .string(JSONRPCRequest.jsonRPCVersion),
            "id": .string(id.rawValue)
        ]
        if let result { object["result"] = result }
        if let error { object["error"] = error.jsonRepresentation }
        return .object(object)
    }
}

// MARK: - 统一消息形态

/// 协议消息：请求、响应或通知。解析先过 StrictJSON（严格 UTF-8、
/// 重复键、安全整数等词法规则），再按形态分类并做信封校验。
public enum JSONRPCMessage: Sendable, Hashable, Codable {
    case request(JSONRPCRequest)
    case notification(JSONRPCNotification)
    case response(JSONRPCResponse)

    /// 从严格 JSON 字节解析并分类。批量请求、非法形态一律拒绝。
    public static func parse(
        _ bytes: [UInt8], bounds: JSONDecodeBounds = .default
    ) throws -> JSONRPCMessage {
        let json = try StrictJSON.parse(bytes, bounds: bounds)
        guard case .object = json else {
            throw ProtocolEnvelopeError.notAnObject
        }
        return try JSONRPCMessage(json: json, path: .root)
    }

    public init(json: JSONValue, path: JSONPath) throws {
        let object = try ProtocolJSON.object(json, path: path)
        try JSONRPCRequest.validateJSONRPCField(object, path: path)
        let hasMethod = object["method"] != nil
        let hasID = object["id"] != nil
        let hasResponseFields = object["result"] != nil || object["error"] != nil
        switch (hasMethod, hasID, hasResponseFields) {
        case (true, true, false):
            self = .request(try JSONRPCRequest(json: json, path: path))
        case (true, false, false):
            self = .notification(try JSONRPCNotification(json: json, path: path))
        case (false, true, _):
            self = .response(try JSONRPCResponse(json: json, path: path))
        case (true, _, true):
            throw ProtocolEnvelopeError.methodWithResponseFields
        case (false, false, _):
            // 无 method 且无 id：既非请求/通知也非合法响应。
            if hasResponseFields {
                throw ProtocolEnvelopeError.missingID
            }
            throw ProtocolEnvelopeError.mixedMessageShape
        }
    }

    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        self = try JSONRPCMessage(json: json, path: JSONPath(codingPath: decoder.codingPath))
    }

    public func encode(to encoder: Encoder) throws {
        try jsonRepresentation.encode(to: encoder)
    }

    /// 编码为 JSONValue（Codable 与帧写入共用的唯一表示）。
    public var jsonRepresentation: JSONValue {
        switch self {
        case .request(let request): return request.jsonRepresentation
        case .notification(let notification): return notification.jsonRepresentation
        case .response(let response): return response.jsonRepresentation
        }
    }
}
