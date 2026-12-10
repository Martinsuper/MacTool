//
// TranslationContract.swift
// MacTool 插件平台 · ServiceContracts 模块 · Translation（T29-02）
//
// 翻译服务契约冻结（docs/plugin-sdk-protocol.md 第 5/10/12/13 节）：
// - 契约 ID `mactool.service.translation`、版本 1.0.0、方法
//   `translate`、副作用 `pure`（翻译不修改本地或远端状态；是否
//   联网与用哪个账户由能力授权与用户选择决定，不改变副作用类别）；
// - 流式翻译以增量帧 `TranslationDeltaChunk` 保序交付：`seq` 从 1
//   连续递增，终态由 `isFinal` 帧与 `TranslationResponse` 的
//   `completionStatus` 双重确认，`lastSeq` 必须与已交付帧数一致；
// - 完成与未完成严格区分：`.completed` 才表示译文完整；断流、
//   到期或取消后的部分译文必须以 `.incomplete` + 原因表达，禁止
//   把部分译文伪装为完整结果；尚未产生任何译文的整体失败走 SDK
//   错误通道，不构造 `TranslationResponse`。
//
// swiftlint:disable force_try
// 理由：契约常量与 schema 数值均为已核对字面量，构造失败属编程错误。

import CoreTypes
import Foundation

/// 翻译契约校验错误：构造、解码与流式组装共用。
public enum TranslationContractError: Error, Equatable, Sendable {
    /// 源文本为空或超长。
    case invalidSourceText
    /// 目标语言为空或标签非法；源语言标签非法时同理（字段名区分）。
    case invalidLanguageTag(field: String, value: String)
    /// 命中上限外的值（领域提示/术语提示超长或超数）。
    case limitExceeded(field: String, limit: Int)
    /// 术语提示重复。
    case duplicateTerminologyHint(String)
    /// 增量帧序号非法（< 1）。
    case invalidSequence(Int)
    /// 增量帧序号不连续（跳号）；expected 为期望的下一个序号。
    case sequenceGap(expected: Int, actual: Int)
    /// 增量帧序号重复或倒序。
    case duplicateOrOutOfOrderSequence(Int)
    /// 已出现终帧后又收到增量帧。
    case chunkAfterFinal
    /// 非终增量帧文本为空。
    case emptyDeltaText(seq: Int)
    /// 终态与原因不一致：`.completed` 携带原因，或 `.incomplete`
    /// 缺少原因。
    case inconsistentCompletionStatus
}

/// 语言标签校验（与 OCR 同规则的受限 BCP 47 式形式）。
enum TranslationLanguageValidation {
    static func isValid(_ tag: String) -> Bool {
        guard !tag.isEmpty, tag.unicodeScalars.count <= 35 else { return false }
        guard !tag.hasPrefix("-"), !tag.hasSuffix("-"), !tag.contains("--") else { return false }
        return tag.allSatisfy { character in
            guard let ascii = character.asciiValue else { return false }
            return (0x30...0x39).contains(ascii)
                || (0x41...0x5A).contains(ascii)
                || (0x61...0x7A).contains(ascii)
                || ascii == 0x2D
        }
    }

    static func validate(_ tag: String, field: String) throws {
        guard isValid(tag) else {
            throw TranslationContractError.invalidLanguageTag(field: field, value: tag)
        }
    }
}

/// 翻译请求 DTO。
public struct TranslationRequest: Sendable, Hashable, Codable {
    /// 源文本（非空，≤ 100_000 码点）。
    public let sourceText: String
    /// 源语言标签；nil 表示自动检测语言。
    public let sourceLanguage: String?
    /// 目标语言标签（必填）。
    public let targetLanguage: String
    /// 领域提示（如 "法律合同"），≤ 256 码点；nil 表示无提示。
    public let domainHint: String?
    /// 术语提示列表，每项 ≤ 256 码点，至多 64 项，去重后保留顺序。
    public let terminologyHints: [String]
    /// 是否流式交付增量帧；非流式时只返回终态响应。
    public let isStreaming: Bool

    public init(
        sourceText: String,
        sourceLanguage: String? = nil,
        targetLanguage: String,
        domainHint: String? = nil,
        terminologyHints: [String] = [],
        isStreaming: Bool = false
    ) throws {
        try Self.validate(
            sourceText: sourceText, sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage, domainHint: domainHint,
            terminologyHints: terminologyHints
        )
        self.sourceText = sourceText
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.domainHint = domainHint
        // 校验已保证项合法；构造时拒绝重复项而非静默去重（见 validate）。
        self.terminologyHints = terminologyHints
        self.isStreaming = isStreaming
    }

    static func validate(
        sourceText: String, sourceLanguage: String?, targetLanguage: String,
        domainHint: String?, terminologyHints: [String]
    ) throws {
        guard !sourceText.isEmpty,
            sourceText.unicodeScalars.count <= TranslationServiceContract.maxSourceTextScalars
        else { throw TranslationContractError.invalidSourceText }
        if let sourceLanguage {
            try TranslationLanguageValidation.validate(sourceLanguage, field: "sourceLanguage")
        }
        try TranslationLanguageValidation.validate(targetLanguage, field: "targetLanguage")
        if let domainHint {
            guard !domainHint.isEmpty,
                domainHint.unicodeScalars.count <= TranslationServiceContract.maxHintScalars
            else {
                throw TranslationContractError.limitExceeded(
                    field: "domainHint", limit: TranslationServiceContract.maxHintScalars)
            }
        }
        guard terminologyHints.count <= TranslationServiceContract.maxTerminologyHints else {
            throw TranslationContractError.limitExceeded(
                field: "terminologyHints", limit: TranslationServiceContract.maxTerminologyHints)
        }
        for hint in terminologyHints {
            guard !hint.isEmpty,
                hint.unicodeScalars.count <= TranslationServiceContract.maxHintScalars
            else {
                throw TranslationContractError.limitExceeded(
                    field: "terminologyHints", limit: TranslationServiceContract.maxHintScalars)
            }
        }
        var seenHints = Set<String>()
        for hint in terminologyHints where !seenHints.insert(hint).inserted {
            throw TranslationContractError.duplicateTerminologyHint(hint)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let sourceText = try container.decode(String.self, forKey: .sourceText)
        let sourceLanguage = try container.decodeIfPresent(String.self, forKey: .sourceLanguage)
        let targetLanguage = try container.decode(String.self, forKey: .targetLanguage)
        let domainHint = try container.decodeIfPresent(String.self, forKey: .domainHint)
        let terminologyHints = try container.decodeIfPresent(
            [String].self, forKey: .terminologyHints) ?? []
        let isStreaming = try container.decodeIfPresent(Bool.self, forKey: .isStreaming) ?? false
        do {
            try Self.validate(
                sourceText: sourceText, sourceLanguage: sourceLanguage,
                targetLanguage: targetLanguage, domainHint: domainHint,
                terminologyHints: terminologyHints
            )
        } catch let error as TranslationContractError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "TranslationRequest 被拒绝：\(error)"
            ))
        }
        self.sourceText = sourceText
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.domainHint = domainHint
        self.terminologyHints = terminologyHints
        self.isStreaming = isStreaming
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sourceText, forKey: .sourceText)
        try container.encodeIfPresent(sourceLanguage, forKey: .sourceLanguage)
        try container.encode(targetLanguage, forKey: .targetLanguage)
        try container.encodeIfPresent(domainHint, forKey: .domainHint)
        try container.encode(terminologyHints, forKey: .terminologyHints)
        try container.encode(isStreaming, forKey: .isStreaming)
    }

    enum CodingKeys: String, CodingKey {
        case sourceText, sourceLanguage, targetLanguage
        case domainHint, terminologyHints, isStreaming
    }
}

/// 流式增量帧：序号、增量文本与终帧标记。
public struct TranslationDeltaChunk: Sendable, Hashable, Codable {
    /// 序号：从 1 起连续递增，常量见组装规则。
    public let seq: Int
    /// 增量译文片段（按序拼接即当前全文）。
    public let deltaText: String
    /// 是否为终帧：true 表示后续不再有增量帧。
    public let isFinal: Bool

    public init(seq: Int, deltaText: String, isFinal: Bool) throws {
        guard seq >= 1 else { throw TranslationContractError.invalidSequence(seq) }
        if !isFinal, deltaText.isEmpty {
            throw TranslationContractError.emptyDeltaText(seq: seq)
        }
        guard deltaText.unicodeScalars.count <= TranslationServiceContract.maxDeltaTextScalars
        else {
            throw TranslationContractError.limitExceeded(
                field: "deltaText", limit: TranslationServiceContract.maxDeltaTextScalars)
        }
        self.seq = seq
        self.deltaText = deltaText
        self.isFinal = isFinal
    }

    /// 组装增量帧序列：校验连续性（跳号/重复/倒序/终帧后追加均抛错），
    /// 返回拼接文本、最后一个序号与是否见到终帧。未见终帧时调用方
    /// 必须把结果记为未完成，不能当作完整译文。
    public static func assemble(_ chunks: [TranslationDeltaChunk]) throws -> TranslationAssembly {
        var text = ""
        var expected = 1
        var sawFinal = false
        for chunk in chunks {
            if sawFinal { throw TranslationContractError.chunkAfterFinal }
            if chunk.seq < expected {
                throw TranslationContractError.duplicateOrOutOfOrderSequence(chunk.seq)
            }
            if chunk.seq > expected {
                throw TranslationContractError.sequenceGap(expected: expected, actual: chunk.seq)
            }
            text += chunk.deltaText
            sawFinal = chunk.isFinal
            expected += 1
        }
        return TranslationAssembly(
            text: text,
            lastSeq: chunks.last?.seq ?? 0,
            sawFinalChunk: sawFinal
        )
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let seq = try container.decode(Int.self, forKey: .seq)
        let deltaText = try container.decode(String.self, forKey: .deltaText)
        let isFinal = try container.decode(Bool.self, forKey: .isFinal)
        do {
            guard seq >= 1 else { throw TranslationContractError.invalidSequence(seq) }
            if !isFinal, deltaText.isEmpty {
                throw TranslationContractError.emptyDeltaText(seq: seq)
            }
            guard deltaText.unicodeScalars.count
                <= TranslationServiceContract.maxDeltaTextScalars
            else {
                throw TranslationContractError.limitExceeded(
                    field: "deltaText", limit: TranslationServiceContract.maxDeltaTextScalars)
            }
        } catch let error as TranslationContractError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "TranslationDeltaChunk 被拒绝：\(error)"
            ))
        }
        self.seq = seq
        self.deltaText = deltaText
        self.isFinal = isFinal
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(seq, forKey: .seq)
        try container.encode(deltaText, forKey: .deltaText)
        try container.encode(isFinal, forKey: .isFinal)
    }

    enum CodingKeys: String, CodingKey {
        case seq, deltaText, isFinal
    }
}

/// 增量帧组装结果。
public struct TranslationAssembly: Sendable, Hashable {
    /// 按序拼接的译文（终帧未到时只是部分译文）。
    public let text: String
    /// 已交付最后一个增量帧的序号；无帧时为 0。
    public let lastSeq: Int
    /// 是否见到终帧。
    public let sawFinalChunk: Bool

    /// 对应的终态状态：见到终帧即完成，否则未完成。
    public var completionStatus: TranslationCompletionStatus {
        sawFinalChunk ? .completed : .incomplete
    }
}

/// 翻译终态状态。
public enum TranslationCompletionStatus: String, Sendable, Codable, Hashable, CaseIterable {
    case completed
    case incomplete
}

/// 未完成原因：仅 `.incomplete` 时出现。
public enum TranslationIncompleteReason: String, Sendable, Codable, Hashable, CaseIterable {
    /// 连接中断（网关/上游断流）。
    case disconnected
    /// 超过操作期限。
    case deadlineExceeded
    /// 收到取消且流已停止。
    case cancelled
    /// Provider 截断输出（长度/配额）。
    case truncated
    /// Provider 中途报错，流以未完成状态终止。
    case providerError
}

/// 翻译终态响应 DTO。完成与未完成由构造强制不自相矛盾。
public struct TranslationResponse: Sendable, Hashable, Codable {
    /// 译文全文（`.incomplete` 时为保留的部分译文，不得当作完整译文展示）。
    public let translatedText: String
    /// 检测到的源语言标签；Provider 未报告时为 nil。
    public let detectedSourceLanguage: String?
    /// 完成状态。
    public let completionStatus: TranslationCompletionStatus
    /// 未完成原因；仅 `.incomplete` 时非 nil。
    public let incompleteReason: TranslationIncompleteReason?
    /// 流式路径已确认的最后一个增量帧序号；非流式或无帧时为 0。
    public let lastSeq: Int

    public init(
        translatedText: String,
        detectedSourceLanguage: String? = nil,
        completionStatus: TranslationCompletionStatus,
        incompleteReason: TranslationIncompleteReason? = nil,
        lastSeq: Int = 0
    ) throws {
        try Self.validate(
            detectedSourceLanguage: detectedSourceLanguage,
            completionStatus: completionStatus,
            incompleteReason: incompleteReason,
            lastSeq: lastSeq
        )
        self.translatedText = translatedText
        self.detectedSourceLanguage = detectedSourceLanguage
        self.completionStatus = completionStatus
        self.incompleteReason = incompleteReason
        self.lastSeq = lastSeq
    }

    static func validate(
        detectedSourceLanguage: String?,
        completionStatus: TranslationCompletionStatus,
        incompleteReason: TranslationIncompleteReason?,
        lastSeq: Int
    ) throws {
        if let detectedSourceLanguage {
            try TranslationLanguageValidation.validate(
                detectedSourceLanguage, field: "detectedSourceLanguage")
        }
        switch completionStatus {
        case .completed:
            guard incompleteReason == nil else {
                throw TranslationContractError.inconsistentCompletionStatus
            }
        case .incomplete:
            guard incompleteReason != nil else {
                throw TranslationContractError.inconsistentCompletionStatus
            }
        }
        guard lastSeq >= 0 else {
            throw TranslationContractError.invalidSequence(lastSeq)
        }
    }

    /// 由组装结果构造终态响应：序号必须与组装的最后一个序号一致；
    /// 未见终帧时调用方必须传入未完成原因。
    public init(
        assembling assembly: TranslationAssembly,
        detectedSourceLanguage: String? = nil,
        incompleteReason: TranslationIncompleteReason? = nil
    ) throws {
        let status = assembly.completionStatus
        try Self.validate(
            detectedSourceLanguage: detectedSourceLanguage,
            completionStatus: status,
            incompleteReason: status == .incomplete ? incompleteReason : nil,
            lastSeq: assembly.lastSeq
        )
        // 未完成却未给原因时 validate 已抛错，此处 reason 与状态一致。
        self.translatedText = assembly.text
        self.detectedSourceLanguage = detectedSourceLanguage
        self.completionStatus = status
        self.incompleteReason = status == .incomplete ? incompleteReason : nil
        self.lastSeq = assembly.lastSeq
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let translatedText = try container.decode(String.self, forKey: .translatedText)
        let detectedSourceLanguage = try container.decodeIfPresent(
            String.self, forKey: .detectedSourceLanguage)
        let completionStatus = try container.decode(
            TranslationCompletionStatus.self, forKey: .completionStatus)
        let incompleteReason = try container.decodeIfPresent(
            TranslationIncompleteReason.self, forKey: .incompleteReason)
        let lastSeq = try container.decodeIfPresent(Int.self, forKey: .lastSeq) ?? 0
        do {
            try Self.validate(
                detectedSourceLanguage: detectedSourceLanguage,
                completionStatus: completionStatus,
                incompleteReason: incompleteReason,
                lastSeq: lastSeq
            )
        } catch let error as TranslationContractError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "TranslationResponse 被拒绝：\(error)"
            ))
        }
        self.translatedText = translatedText
        self.detectedSourceLanguage = detectedSourceLanguage
        self.completionStatus = completionStatus
        self.incompleteReason = incompleteReason
        self.lastSeq = lastSeq
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(translatedText, forKey: .translatedText)
        try container.encodeIfPresent(detectedSourceLanguage, forKey: .detectedSourceLanguage)
        try container.encode(completionStatus, forKey: .completionStatus)
        try container.encodeIfPresent(incompleteReason, forKey: .incompleteReason)
        try container.encode(lastSeq, forKey: .lastSeq)
    }

    enum CodingKeys: String, CodingKey {
        case translatedText, detectedSourceLanguage, completionStatus
        case incompleteReason, lastSeq
    }
}

/// 翻译契约冻结常量与 JSON Schema（T29-02）。
public enum TranslationServiceContract {
    /// 冻结契约 ID。
    public static let contractID: ServiceContractID = try! ServiceContractID(
        "mactool.service.translation")
    /// 冻结契约版本 1.0.0。
    public static let contractVersion: SemanticVersion = try! SemanticVersion(parsing: "1.0.0")
    /// 冻结方法 ID。
    public static let methodID: MethodID = try! MethodID("translate")
    /// 冻结副作用类别：翻译为纯计算语义（无状态变更）。
    public static let effect: EffectKind = .pure
    /// 源文本码点上限。
    public static let maxSourceTextScalars = 100_000
    /// 提示文本码点上限（领域/术语）。
    public static let maxHintScalars = 256
    /// 术语提示项数上限。
    public static let maxTerminologyHints = 64
    /// 单增量帧文本码点上限（远小于流块 32 KiB 上限，契约层保守收紧）。
    public static let maxDeltaTextScalars = 32_768

    // MARK: Schema

    public static let requestSchema: JSONSchema = makeRequestSchema()
    public static let deltaChunkSchema: JSONSchema = makeDeltaChunkSchema()
    public static let responseSchema: JSONSchema = makeResponseSchema()

    private static func makeRequestSchema() -> JSONSchema {
        JSONSchema(
            types: [.object],
            properties: [
                "sourceText": JSONSchema(
                    types: [.string], minLength: 1, maxLength: maxSourceTextScalars),
                "sourceLanguage": languageSchema(),
                "targetLanguage": languageSchema(),
                "domainHint": JSONSchema(types: [.string], minLength: 1, maxLength: maxHintScalars),
                "terminologyHints": JSONSchema(
                    types: [.array],
                    items: JSONSchema(types: [.string], minLength: 1, maxLength: maxHintScalars),
                    maxItems: maxTerminologyHints
                ),
                "isStreaming": JSONSchema(types: [.boolean])
            ],
            required: ["sourceText", "targetLanguage"],
            additionalProperties: false
        )
    }

    private static func makeDeltaChunkSchema() -> JSONSchema {
        JSONSchema(
            types: [.object],
            properties: [
                "seq": JSONSchema(
                    types: [.integer], minimum: try! JSONNumber(Int64(1))),
                "deltaText": JSONSchema(
                    types: [.string], maxLength: maxDeltaTextScalars),
                "isFinal": JSONSchema(types: [.boolean])
            ],
            required: ["seq", "deltaText", "isFinal"],
            additionalProperties: false
        )
    }

    private static func makeResponseSchema() -> JSONSchema {
        // `completed` 与 `incompleteReason` 的互斥不在本子集表达，
        // 由 DTO 构造/解码强制（见 TranslationResponse.validate）。
        JSONSchema(
            types: [.object],
            properties: [
                "translatedText": JSONSchema(types: [.string], maxLength: maxSourceTextScalars * 4),
                "detectedSourceLanguage": languageSchema(),
                "completionStatus": JSONSchema(
                    types: [.string],
                    enum: TranslationCompletionStatus.allCases.map { JSONValue.string($0.rawValue) }
                ),
                "incompleteReason": JSONSchema(
                    types: [.string],
                    enum: TranslationIncompleteReason.allCases.map { JSONValue.string($0.rawValue) }
                ),
                "lastSeq": JSONSchema(
                    types: [.integer], minimum: try! JSONNumber(Int64(0)))
            ],
            required: ["translatedText", "completionStatus"],
            additionalProperties: false
        )
    }

    private static func languageSchema() -> JSONSchema {
        JSONSchema(types: [.string], minLength: 1, maxLength: 35)
    }
}

// swiftlint:enable force_try
