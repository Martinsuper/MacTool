//
// UploadContract.swift
// MacTool 插件平台 · ServiceContracts 模块 · Upload（T29-03）
//
// 上传服务契约冻结（docs/plugin-architecture.md 第 6/7 节、
// docs/plugin-sdk-protocol.md 第 5/9/12/13 节）：
// - 契约 ID `mactool.service.upload`、版本 1.0.0、方法
//   `upload-object`（MethodID 为命名空间 ID，只允许小写，故不用
//   驼峰写法）、副作用严格为 `remoteMutation`，禁止声明为
//   pure/safe：插件不能单方面把远端写入提升为可安全重试；
// - 请求只携带宿主资源句柄与账户配置引用 `accountRef`，绝不携带
//   明文密钥（密钥归凭据设施，见架构第 8 节）；
// - 成功、进度与结果未知（`SideEffectOutcome.unknown`）三类终态/
//   事件分开表达；结果未知时显式禁止自动重放
//   （`allowsAutomaticReplay == false`、`retryAdvice == .never`）。
//
// swiftlint:disable force_try
// 理由：契约常量与 schema 数值均为已核对字面量，构造失败属编程错误。

import CoreTypes
import Foundation

/// 上传契约校验错误：构造与解码共用。
public enum UploadContractError: Error, Equatable, Sendable {
    /// `objectKey` 为空、超长或命中路径穿越规则。
    case invalidObjectKey(String)
    /// SHA-256 非 64 位小写十六进制。
    case invalidSHA256(String)
    /// MIME 类型格式非法。
    case invalidMIMEType(String)
    /// 账户引用为空、超长或含空白/控制字符。
    case invalidAccountReference(String)
    /// 字节数非法（负数）或进度已传字节超过总字节。
    case invalidByteCount(field: String)
    /// 访问 URL 非 https 或不可解析。
    case invalidAccessURL(String)
    /// 远端对象标识为空、超长或含控制字符。
    case invalidObjectID(String)
    /// 历史去重键非法（空、超长或含不可见/路径字符）。
    case invalidHistoryDedupeKey(String)
    /// 副作用终态与 DTO 类型不一致（如成功响应不是 committed、
    /// 未知响应不是 unknown 或允许自动重放）。
    case inconsistentOutcome
}

/// 上传对象键校验：禁止路径穿越与歧义写法。
public enum UploadObjectKeyValidator {
    /// objectKey 码点上限。
    public static let maxScalars = 1024

    /// 合法才返回 true。规则：非空且 ≤ 上限、无首尾空白、无反斜杠、
    /// 无控制字符、不以 `/` 开头或结尾、无空段（`//`）、任一段不得
    /// 为 `.` 或 `..`、不含 URL scheme 形式的 `://`。
    public static func isValid(_ objectKey: String) -> Bool {
        guard !objectKey.isEmpty,
            objectKey.unicodeScalars.count <= maxScalars,
            objectKey.unicodeScalars.first != UnicodeScalar(0x2F),
            objectKey.unicodeScalars.last != UnicodeScalar(0x2F)
        else { return false }
        guard objectKey == objectKey.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        guard !objectKey.contains("\\"), !objectKey.contains("://") else { return false }
        for scalar in objectKey.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F {
            return false
        }
        let segments = objectKey.split(separator: "/", omittingEmptySubsequences: false)
        return segments.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    static func validate(_ objectKey: String) throws {
        guard isValid(objectKey) else {
            throw UploadContractError.invalidObjectKey(objectKey)
        }
    }
}

/// SHA-256 与 MIME 类型的共用校验。
enum UploadValueValidation {
    static func validateSHA256(_ value: String) throws {
        let isHex = value.count == 64 && value.allSatisfy { character in
            guard let ascii = character.asciiValue else { return false }
            return (0x30...0x39).contains(ascii) || (0x61...0x66).contains(ascii)
        }
        guard isHex else { throw UploadContractError.invalidSHA256(value) }
    }

    static func validateMIMEType(_ value: String) throws {
        // 形式为 type/subtype 的小写 token，不接受参数（如 ; charset=）。
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ isMIMEPart($0) }) else {
            throw UploadContractError.invalidMIMEType(value)
        }
    }

    private static func isMIMEPart(_ part: Substring) -> Bool {
        guard !part.isEmpty, part.count <= 127 else { return false }
        return part.allSatisfy { character in
            guard let ascii = character.asciiValue else { return false }
            switch ascii {
            case 0x30...0x39, 0x61...0x7A, 0x2D, 0x2E, 0x2B: return true // 数字/小写/-/./+
            default: return false
            }
        }
    }

    static func validateAccountReference(_ value: String) throws {
        guard !value.isEmpty, value.unicodeScalars.count <= 128,
            !value.contains(where: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }),
            value.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F })
        else { throw UploadContractError.invalidAccountReference(value) }
    }
}

/// 上传请求 DTO：内容以资源句柄给出，账户仅以配置引用给出。
public struct UploadRequest: Sendable, Hashable, Codable {
    /// 内容资源句柄（宿主分配；内容不可由插件原地改写）。
    public let resourceID: ResourceID
    /// 远端对象键（见 `UploadObjectKeyValidator`，禁止路径穿越）。
    public let objectKey: String
    /// 可选期望 MIME 类型（小写 `type/subtype`，无参数）。
    public let mimeType: String?
    /// 可选期望 SHA-256（64 位小写十六进制）；用于传输完整性预期。
    public let sha256: String?
    /// 期望上传字节数；非负。存在时与资源实际长度不一致由 Provider 拒绝。
    public let byteLength: Int64?
    /// 账户配置引用（配置 ID，非密钥本身，如 `cfg-aliyun-main`）。
    public let accountRef: String

    public init(
        resourceID: ResourceID,
        objectKey: String,
        mimeType: String? = nil,
        sha256: String? = nil,
        byteLength: Int64? = nil,
        accountRef: String
    ) throws {
        try Self.validate(
            objectKey: objectKey, mimeType: mimeType, sha256: sha256,
            byteLength: byteLength, accountRef: accountRef
        )
        self.resourceID = resourceID
        self.objectKey = objectKey
        self.mimeType = mimeType
        self.sha256 = sha256
        self.byteLength = byteLength
        self.accountRef = accountRef
    }

    static func validate(
        objectKey: String, mimeType: String?, sha256: String?,
        byteLength: Int64?, accountRef: String
    ) throws {
        try UploadObjectKeyValidator.validate(objectKey)
        if let mimeType { try UploadValueValidation.validateMIMEType(mimeType) }
        if let sha256 { try UploadValueValidation.validateSHA256(sha256) }
        if let byteLength, byteLength < 0 {
            throw UploadContractError.invalidByteCount(field: "byteLength")
        }
        try UploadValueValidation.validateAccountReference(accountRef)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let resourceID = try container.decode(ResourceID.self, forKey: .resourceID)
        let objectKey = try container.decode(String.self, forKey: .objectKey)
        let mimeType = try container.decodeIfPresent(String.self, forKey: .mimeType)
        let sha256 = try container.decodeIfPresent(String.self, forKey: .sha256)
        let byteLength = try container.decodeIfPresent(Int64.self, forKey: .byteLength)
        let accountRef = try container.decode(String.self, forKey: .accountRef)
        do {
            try Self.validate(
                objectKey: objectKey, mimeType: mimeType, sha256: sha256,
                byteLength: byteLength, accountRef: accountRef
            )
        } catch let error as UploadContractError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "UploadRequest 被拒绝：\(error)"
            ))
        }
        self.resourceID = resourceID
        self.objectKey = objectKey
        self.mimeType = mimeType
        self.sha256 = sha256
        self.byteLength = byteLength
        self.accountRef = accountRef
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(resourceID, forKey: .resourceID)
        try container.encode(objectKey, forKey: .objectKey)
        try container.encodeIfPresent(mimeType, forKey: .mimeType)
        try container.encodeIfPresent(sha256, forKey: .sha256)
        try container.encodeIfPresent(byteLength, forKey: .byteLength)
        try container.encode(accountRef, forKey: .accountRef)
    }

    enum CodingKeys: String, CodingKey {
        case resourceID, objectKey, mimeType, sha256, byteLength, accountRef
    }
}

/// 上传进度事件：已传字节 / 总字节（可合并丢弃的进度，非正文流）。
public struct UploadProgressEvent: Sendable, Hashable, Codable {
    public let uploadedBytes: Int64
    public let totalBytes: Int64

    /// 进度分数：总字节为 0 时为 0（空文件完成由终态表达）。
    public var fraction: Double {
        totalBytes == 0 ? 0 : Double(uploadedBytes) / Double(totalBytes)
    }

    public init(uploadedBytes: Int64, totalBytes: Int64) throws {
        guard uploadedBytes >= 0 else {
            throw UploadContractError.invalidByteCount(field: "uploadedBytes")
        }
        guard totalBytes >= 0 else {
            throw UploadContractError.invalidByteCount(field: "totalBytes")
        }
        guard uploadedBytes <= totalBytes else {
            throw UploadContractError.invalidByteCount(field: "uploadedBytes")
        }
        self.uploadedBytes = uploadedBytes
        self.totalBytes = totalBytes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let uploadedBytes = try container.decode(Int64.self, forKey: .uploadedBytes)
        let totalBytes = try container.decode(Int64.self, forKey: .totalBytes)
        do {
            _ = try UploadProgressEvent(uploadedBytes: uploadedBytes, totalBytes: totalBytes)
        } catch let error as UploadContractError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "UploadProgressEvent 被拒绝：\(error)"
            ))
        }
        self.uploadedBytes = uploadedBytes
        self.totalBytes = totalBytes
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(uploadedBytes, forKey: .uploadedBytes)
        try container.encode(totalBytes, forKey: .totalBytes)
    }

    enum CodingKeys: String, CodingKey {
        case uploadedBytes, totalBytes
    }
}

/// 上传历史提示：由统一上传协调器按去重键只记录一次历史。
public struct UploadHistoryHint: Sendable, Hashable, Codable {
    /// 历史去重键：操作级不透明键（可见 ASCII、无路径分隔符）。
    public let dedupeKey: String

    public init(dedupeKey: String) throws {
        guard !dedupeKey.isEmpty, dedupeKey.unicodeScalars.count <= 256,
            dedupeKey.unicodeScalars.allSatisfy({ scalar in
                (0x21...0x7E).contains(scalar.value) && scalar.value != 0x2F && scalar.value != 0x5C
            })
        else { throw UploadContractError.invalidHistoryDedupeKey(dedupeKey) }
        self.dedupeKey = dedupeKey
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let dedupeKey = try container.decode(String.self, forKey: .dedupeKey)
        do {
            _ = try UploadHistoryHint(dedupeKey: dedupeKey)
        } catch let error as UploadContractError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "UploadHistoryHint 被拒绝：\(error)"
            ))
        }
        self.dedupeKey = dedupeKey
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(dedupeKey, forKey: .dedupeKey)
    }

    enum CodingKeys: String, CodingKey { case dedupeKey }
}

/// 上传成功响应 DTO：副作用已确认（`committed`）。
public struct UploadSuccessResponse: Sendable, Hashable, Codable {
    /// 请求的对象键回显。
    public let objectKey: String
    /// 远端对象标识（Provider 返回的唯一对象 ID）。
    public let objectID: String
    /// 访问 URL（公开或签名后的可访问地址）；私有桶可为 nil。
    /// 存在时必须为 https URL。
    public let accessURL: String?
    /// 服务端确认内容的 SHA-256（64 位小写十六进制）。
    public let sha256: String
    /// 副作用事实：成功必须为 `.committed`。
    public let sideEffectOutcome: SideEffectOutcome
    /// 上传历史记录提示（协调器据此去重只记一次）。
    public let historyHint: UploadHistoryHint

    public init(
        objectKey: String,
        objectID: String,
        accessURL: String? = nil,
        sha256: String,
        sideEffectOutcome: SideEffectOutcome = .committed,
        historyHint: UploadHistoryHint
    ) throws {
        try Self.validate(
            objectKey: objectKey, objectID: objectID, accessURL: accessURL,
            sha256: sha256, sideEffectOutcome: sideEffectOutcome
        )
        self.objectKey = objectKey
        self.objectID = objectID
        self.accessURL = accessURL
        self.sha256 = sha256
        self.sideEffectOutcome = sideEffectOutcome
        self.historyHint = historyHint
    }

    static func validate(
        objectKey: String, objectID: String, accessURL: String?,
        sha256: String, sideEffectOutcome: SideEffectOutcome
    ) throws {
        try UploadObjectKeyValidator.validate(objectKey)
        guard !objectID.isEmpty, objectID.unicodeScalars.count <= 1024,
            objectID.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F })
        else { throw UploadContractError.invalidObjectID(objectID) }
        if let accessURL {
            guard let url = URL(string: accessURL), url.scheme == "https",
                url.host != nil, !accessURL.isEmpty, accessURL.unicodeScalars.count <= 2048
            else { throw UploadContractError.invalidAccessURL(accessURL) }
        }
        try UploadValueValidation.validateSHA256(sha256)
        guard sideEffectOutcome == .committed else {
            throw UploadContractError.inconsistentOutcome
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let objectKey = try container.decode(String.self, forKey: .objectKey)
        let objectID = try container.decode(String.self, forKey: .objectID)
        let accessURL = try container.decodeIfPresent(String.self, forKey: .accessURL)
        let sha256 = try container.decode(String.self, forKey: .sha256)
        let sideEffectOutcome = try container.decode(
            SideEffectOutcome.self, forKey: .sideEffectOutcome)
        let historyHint = try container.decode(UploadHistoryHint.self, forKey: .historyHint)
        do {
            try Self.validate(
                objectKey: objectKey, objectID: objectID, accessURL: accessURL,
                sha256: sha256, sideEffectOutcome: sideEffectOutcome
            )
        } catch let error as UploadContractError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "UploadSuccessResponse 被拒绝：\(error)"
            ))
        }
        self.objectKey = objectKey
        self.objectID = objectID
        self.accessURL = accessURL
        self.sha256 = sha256
        self.sideEffectOutcome = sideEffectOutcome
        self.historyHint = historyHint
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(objectKey, forKey: .objectKey)
        try container.encode(objectID, forKey: .objectID)
        try container.encodeIfPresent(accessURL, forKey: .accessURL)
        try container.encode(sha256, forKey: .sha256)
        try container.encode(sideEffectOutcome, forKey: .sideEffectOutcome)
        try container.encode(historyHint, forKey: .historyHint)
    }

    enum CodingKeys: String, CodingKey {
        case objectKey, objectID, accessURL, sha256, sideEffectOutcome, historyHint
    }
}

/// 结果未知的原因。
public enum UploadUnknownReason: String, Sendable, Codable, Hashable, CaseIterable {
    /// 连接在远端受理后丢失。
    case connectionLost
    /// 操作期限到达时远端结果无法确定。
    case deadlineExceeded
    /// 已派发后收到取消，远端是否完成无法判断。
    case cancelledAfterDispatch
    /// Provider 超时且未返回可确认结果。
    case providerTimeout
}

/// 上传结果未知 DTO：显式禁止自动重放。
public struct UploadUnknownResponse: Sendable, Hashable, Codable {
    public let objectKey: String
    /// 若 Provider 已返回部分标识，可携带以便后续对账；未知时为 nil。
    public let remoteObjectIDIfKnown: String?
    /// 无法确定结果的原因。
    public let unknownReason: UploadUnknownReason
    /// 副作用事实：必须为 `.unknown`。
    public let sideEffectOutcome: SideEffectOutcome
    /// 重试建议：未知结果必须为 `.never`。
    public let retryAdvice: RetryAdvice
    /// 是否允许自动重放：必须为 false（宿主不得据此重发上传）。
    public let allowsAutomaticReplay: Bool

    public init(
        objectKey: String,
        remoteObjectIDIfKnown: String? = nil,
        unknownReason: UploadUnknownReason,
        sideEffectOutcome: SideEffectOutcome = .unknown,
        retryAdvice: RetryAdvice = .never,
        allowsAutomaticReplay: Bool = false
    ) throws {
        try Self.validate(
            objectKey: objectKey, remoteObjectIDIfKnown: remoteObjectIDIfKnown,
            sideEffectOutcome: sideEffectOutcome, retryAdvice: retryAdvice,
            allowsAutomaticReplay: allowsAutomaticReplay
        )
        self.objectKey = objectKey
        self.remoteObjectIDIfKnown = remoteObjectIDIfKnown
        self.unknownReason = unknownReason
        self.sideEffectOutcome = sideEffectOutcome
        self.retryAdvice = retryAdvice
        self.allowsAutomaticReplay = allowsAutomaticReplay
    }

    static func validate(
        objectKey: String, remoteObjectIDIfKnown: String?,
        sideEffectOutcome: SideEffectOutcome, retryAdvice: RetryAdvice,
        allowsAutomaticReplay: Bool
    ) throws {
        try UploadObjectKeyValidator.validate(objectKey)
        if let remoteObjectIDIfKnown {
            guard !remoteObjectIDIfKnown.isEmpty,
                remoteObjectIDIfKnown.unicodeScalars.count <= 1024,
                remoteObjectIDIfKnown.unicodeScalars.allSatisfy({
                    $0.value >= 0x20 && $0.value != 0x7F
                })
            else { throw UploadContractError.invalidObjectID(remoteObjectIDIfKnown) }
        }
        guard sideEffectOutcome == .unknown, retryAdvice == .never,
            allowsAutomaticReplay == false
        else { throw UploadContractError.inconsistentOutcome }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let objectKey = try container.decode(String.self, forKey: .objectKey)
        let remoteObjectIDIfKnown = try container.decodeIfPresent(
            String.self, forKey: .remoteObjectIDIfKnown)
        let unknownReason = try container.decode(UploadUnknownReason.self, forKey: .unknownReason)
        let sideEffectOutcome = try container.decode(
            SideEffectOutcome.self, forKey: .sideEffectOutcome)
        let retryAdvice = try container.decode(RetryAdvice.self, forKey: .retryAdvice)
        let allowsAutomaticReplay = try container.decode(
            Bool.self, forKey: .allowsAutomaticReplay)
        do {
            try Self.validate(
                objectKey: objectKey, remoteObjectIDIfKnown: remoteObjectIDIfKnown,
                sideEffectOutcome: sideEffectOutcome, retryAdvice: retryAdvice,
                allowsAutomaticReplay: allowsAutomaticReplay
            )
        } catch let error as UploadContractError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "UploadUnknownResponse 被拒绝：\(error)"
            ))
        }
        self.objectKey = objectKey
        self.remoteObjectIDIfKnown = remoteObjectIDIfKnown
        self.unknownReason = unknownReason
        self.sideEffectOutcome = sideEffectOutcome
        self.retryAdvice = retryAdvice
        self.allowsAutomaticReplay = allowsAutomaticReplay
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(objectKey, forKey: .objectKey)
        try container.encodeIfPresent(remoteObjectIDIfKnown, forKey: .remoteObjectIDIfKnown)
        try container.encode(unknownReason, forKey: .unknownReason)
        try container.encode(sideEffectOutcome, forKey: .sideEffectOutcome)
        try container.encode(retryAdvice, forKey: .retryAdvice)
        try container.encode(allowsAutomaticReplay, forKey: .allowsAutomaticReplay)
    }

    enum CodingKeys: String, CodingKey {
        case objectKey, remoteObjectIDIfKnown, unknownReason
        case sideEffectOutcome, retryAdvice, allowsAutomaticReplay
    }
}

/// 上传终态联合：成功或结果未知（无「失败但已提交」以外的中间态）。
public enum UploadObjectOutcome: Sendable, Hashable {
    case succeeded(UploadSuccessResponse)
    case unknown(UploadUnknownResponse)

    /// 对应副作用事实。
    public var sideEffectOutcome: SideEffectOutcome {
        switch self {
        case .succeeded(let response): return response.sideEffectOutcome
        case .unknown(let response): return response.sideEffectOutcome
        }
    }
}

extension UploadObjectOutcome: Codable {
    private struct OutcomeProbe: Decodable {
        let sideEffectOutcome: SideEffectOutcome
    }

    public init(from decoder: Decoder) throws {
        let probe = try decoder.singleValueContainer().decode(OutcomeProbe.self)
        switch probe.sideEffectOutcome {
        case .committed:
            self = .succeeded(try UploadSuccessResponse(from: decoder))
        case .unknown:
            self = .unknown(try UploadUnknownResponse(from: decoder))
        case .none:
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "上传终态不能为 SideEffectOutcome.none"
            ))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .succeeded(let response): try response.encode(to: encoder)
        case .unknown(let response): try response.encode(to: encoder)
        }
    }
}

/// 上传契约冻结常量与 JSON Schema（T29-03）。
public enum UploadServiceContract {
    /// 冻结契约 ID。
    public static let contractID: ServiceContractID = try! ServiceContractID(
        "mactool.service.upload")
    /// 冻结契约版本 1.0.0。
    public static let contractVersion: SemanticVersion = try! SemanticVersion(parsing: "1.0.0")
    /// 冻结方法 ID（命名空间规则只允许小写字母/数字/点/连字符）。
    public static let methodID: MethodID = try! MethodID("upload-object")
    /// 严格冻结为 remoteMutation：禁止声明为 pure/safe。
    public static let effect: EffectKind = .remoteMutation
    /// 自动重放恒禁止。
    public static let allowsAutomaticReplay = false
    /// 未知结果的重试建议恒为 never。
    public static let unknownRetryAdvice: RetryAdvice = .never

    // MARK: Schema

    public static let requestSchema: JSONSchema = makeRequestSchema()
    public static let progressSchema: JSONSchema = makeProgressSchema()
    public static let successSchema: JSONSchema = makeSuccessSchema()
    public static let unknownSchema: JSONSchema = makeUnknownSchema()

    private static func makeRequestSchema() -> JSONSchema {
        JSONSchema(
            types: [.object],
            properties: [
                "resourceID": JSONSchema(types: [.string], minLength: 1, maxLength: 256),
                "objectKey": JSONSchema(
                    types: [.string], minLength: 1, maxLength: UploadObjectKeyValidator.maxScalars),
                "mimeType": JSONSchema(types: [.string], minLength: 3, maxLength: 255),
                "sha256": sha256Schema(),
                "byteLength": JSONSchema(
                    types: [.integer], minimum: try! JSONNumber(Int64(0))),
                "accountRef": JSONSchema(types: [.string], minLength: 1, maxLength: 128)
            ],
            required: ["resourceID", "objectKey", "accountRef"],
            additionalProperties: false
        )
    }

    private static func makeProgressSchema() -> JSONSchema {
        JSONSchema(
            types: [.object],
            properties: [
                "uploadedBytes": JSONSchema(
                    types: [.integer], minimum: try! JSONNumber(Int64(0))),
                "totalBytes": JSONSchema(
                    types: [.integer], minimum: try! JSONNumber(Int64(0)))
            ],
            required: ["uploadedBytes", "totalBytes"],
            additionalProperties: false
        )
    }

    private static func makeSuccessSchema() -> JSONSchema {
        JSONSchema(
            types: [.object],
            properties: [
                "objectKey": JSONSchema(
                    types: [.string], minLength: 1, maxLength: UploadObjectKeyValidator.maxScalars),
                "objectID": JSONSchema(types: [.string], minLength: 1, maxLength: 1024),
                "accessURL": JSONSchema(types: [.string], minLength: 1, maxLength: 2048),
                "sha256": sha256Schema(),
                "sideEffectOutcome": JSONSchema(
                    types: [.string], const: JSONValue.string(SideEffectOutcome.committed.rawValue)),
                "historyHint": JSONSchema(
                    types: [.object],
                    properties: [
                        "dedupeKey": JSONSchema(types: [.string], minLength: 1, maxLength: 256)
                    ],
                    required: ["dedupeKey"],
                    additionalProperties: false
                )
            ],
            required: ["objectKey", "objectID", "sha256", "sideEffectOutcome", "historyHint"],
            additionalProperties: false
        )
    }

    private static func makeUnknownSchema() -> JSONSchema {
        JSONSchema(
            types: [.object],
            properties: [
                "objectKey": JSONSchema(
                    types: [.string], minLength: 1, maxLength: UploadObjectKeyValidator.maxScalars),
                "remoteObjectIDIfKnown": JSONSchema(
                    types: [.string], minLength: 1, maxLength: 1024),
                "unknownReason": JSONSchema(
                    types: [.string],
                    enum: UploadUnknownReason.allCases.map { JSONValue.string($0.rawValue) }
                ),
                "sideEffectOutcome": JSONSchema(
                    types: [.string], const: JSONValue.string(SideEffectOutcome.unknown.rawValue)),
                "retryAdvice": JSONSchema(
                    types: [.string], const: JSONValue.string(RetryAdvice.never.rawValue)),
                "allowsAutomaticReplay": JSONSchema(types: [.boolean], const: JSONValue.bool(false))
            ],
            required: [
                "objectKey", "unknownReason", "sideEffectOutcome",
                "retryAdvice", "allowsAutomaticReplay"
            ],
            additionalProperties: false
        )
    }

    private static func sha256Schema() -> JSONSchema {
        JSONSchema(
            types: [.string], minLength: 64, maxLength: 64,
            pattern: "^[0-9a-f]{64}$"
        )
    }
}

// swiftlint:enable force_try
