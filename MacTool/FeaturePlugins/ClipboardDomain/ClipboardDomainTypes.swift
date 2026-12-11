//
// ClipboardDomainTypes.swift
// MacTool 插件平台 · FeaturePlugins 模块 · ClipboardDomain
//
// 剪贴板领域值类型（T46，docs/plugin-implementation-tasks.md T46）：
// - 本域只以自身值类型建模（条目 / 格式数据 / 短语 / 短语集），不导入
//   PlatformServices 的剪贴板原语类型；宿主装配层负责原语与本域类型
//   之间的映射，格式一律按统一类型标识（UTI）字符串表达；
// - 条目构造校验：至少一项格式、同一 UTI 不重复、单项与单条目总字节
//   上限可注入（缺省对齐 ProtocolQuotas：单项 maxChunkBytes、单条目
//   maxFrameBytes）；非法结构抛 invalidState、超限抛 quotaExceeded，
//   消息与 details 只含字节数与上限，不回显格式正文；
// - 内容键为格式种类与字节的确定性规范编码摘要（按 UTI 排序后以
//   StrictJSON 编码再取 SHA-256，复用 T23 FeatureDigest.sha256Hex），
//   格式输入顺序不影响去重结果；
// - 短语触发词构造时去除首尾空白后存储，触发词非空、值集合非空且
//   值不为空串；短语集内触发词按去空白、大小写不敏感唯一。
//

import CryptoKit
import Foundation
import PluginSDK

// MARK: - 额度

/// 剪贴板领域额度（可注入）：单项格式字节、单条目总字节为条目级上限，
/// 条目数与存储总字节为容量级上限。缺省单项 / 单条目对齐
/// `ProtocolQuotas.maxChunkBytes` / `maxFrameBytes`（与剪贴板原语
/// 写入校验同一口径）。
public struct ClipboardDomainLimits: Sendable, Hashable {
    /// 单项格式数据字节上限。
    public let maxFormatItemBytes: Int64
    /// 单条目格式字节总和上限。
    public let maxEntryBytes: Int64
    /// 存储内条目数上限。
    public let maxEntryCount: Int
    /// 存储内全部条目字节总和上限。
    public let maxTotalBytes: Int64

    /// 1.0 缺省额度：条目数 500、存储总量 64 MiB。
    public static let defaults = ClipboardDomainLimits(
        uncheckedMaxFormatItemBytes: Int64(ProtocolQuotas.maxChunkBytes),
        maxEntryBytes: Int64(ProtocolQuotas.maxFrameBytes),
        maxEntryCount: 500,
        maxTotalBytes: 64 * 1024 * 1024
    )

    /// 仅结构校验用额度（解码历史持久化时不因当前运行额度收缩而误判
    /// 损坏；容量治理在写入与归档入口另行执行）。
    static let structuralOnly = ClipboardDomainLimits(
        uncheckedMaxFormatItemBytes: Int64.max,
        maxEntryBytes: Int64.max,
        maxEntryCount: Int.max,
        maxTotalBytes: Int64.max
    )

    /// 公开构造：各额度必须为正数。
    public init(
        maxFormatItemBytes: Int64 = Int64(ProtocolQuotas.maxChunkBytes),
        maxEntryBytes: Int64 = Int64(ProtocolQuotas.maxFrameBytes),
        maxEntryCount: Int = 500,
        maxTotalBytes: Int64 = 64 * 1024 * 1024
    ) throws {
        guard maxFormatItemBytes > 0, maxEntryBytes > 0,
            maxEntryCount > 0, maxTotalBytes > 0 else {
            throw PluginError.invalidState(
                "剪贴板领域额度必须为正数",
                details: .object([
                    "maxFormatItemBytes": .number(.int(maxFormatItemBytes)),
                    "maxEntryBytes": .number(.int(maxEntryBytes)),
                    "maxEntryCount": .number(.int(Int64(maxEntryCount))),
                    "maxTotalBytes": .number(.int(maxTotalBytes))
                ])
            )
        }
        self.init(
            uncheckedMaxFormatItemBytes: maxFormatItemBytes,
            maxEntryBytes: maxEntryBytes,
            maxEntryCount: maxEntryCount,
            maxTotalBytes: maxTotalBytes
        )
    }

    init(
        uncheckedMaxFormatItemBytes: Int64,
        maxEntryBytes: Int64,
        maxEntryCount: Int,
        maxTotalBytes: Int64
    ) {
        self.maxFormatItemBytes = uncheckedMaxFormatItemBytes
        self.maxEntryBytes = maxEntryBytes
        self.maxEntryCount = maxEntryCount
        self.maxTotalBytes = maxTotalBytes
    }
}

// MARK: - 共享校验

/// 本域共享的标识与统一类型标识校验（规则与剪贴板原语的自定义
/// 类型标识校验同一口径：非空且不含空白或控制字符）。
enum ClipboardDomainValidation {
    static func validatedUniformTypeIdentifier(_ identifier: String) throws -> String {
        let containsForbidden = identifier.unicodeScalars.contains { scalar in
            CharacterSet.whitespacesAndNewlines.contains(scalar)
                || CharacterSet.controlCharacters.contains(scalar)
        }
        guard !identifier.isEmpty, !containsForbidden else {
            throw PluginError.invalidState(
                "剪贴板统一类型标识不能为空且不能包含空白或控制字符"
            )
        }
        return identifier
    }

    static func validatedIdentifier(_ rawValue: String, label: String) throws -> String {
        let containsForbidden = rawValue.unicodeScalars.contains { scalar in
            CharacterSet.whitespacesAndNewlines.contains(scalar)
                || CharacterSet.controlCharacters.contains(scalar)
        }
        guard !rawValue.isEmpty, !containsForbidden else {
            throw PluginError.invalidState(
                "\(label)不能为空且不能包含空白或控制字符"
            )
        }
        return rawValue
    }
}

/// 解码失败（内部）：只携带损坏类别，供存储层组装完整诊断
/// （字节数、期望模式版本不从条目解码层泄漏）。
enum ClipboardDomainDecodeFailure: Error {
    case category(ClipboardDomainCorruptionCategory)
}

// MARK: - 损坏诊断

/// 剪贴板领域数据损坏类别：诊断错误只携带类别、字节数与期望
/// 模式版本，绝不回显原始内容（docs/plugin-sdk-protocol.md 第 12 节）。
public enum ClipboardDomainCorruptionCategory: String, Sendable, Equatable, CaseIterable {
    /// 字节不可解码（非法 UTF-8、语法错误、超出严格 JSON 界限等）。
    case undecodable
    /// 可解码但形态非法（缺失/多余键、类型不符、字段校验失败等）。
    case invalidShape
    /// 模式版本高于本实现支持值（未来版本数据）。
    case unsupportedSchemaVersion
    /// 持久化数据中同一条目 ID 出现多次。
    case duplicateEntryID
    /// 两条条目的内容键相同（规范编码摘要碰撞即重复内容）。
    case duplicateContentKey
    /// 持久化数据中同一短语集 ID 出现多次。
    case duplicatePhraseSetID
    /// 短语集内触发词重复（去空白、大小写不敏感）。
    case duplicatePhraseTrigger
    /// 归档载荷摘要与载荷内容不符（被篡改或摘要错误）。
    case digestMismatch
}

/// 剪贴板领域数据损坏诊断：仅含字节数、失败类别与期望模式版本。
public struct ClipboardDomainCorruptionDiagnostic: Error, Sendable, Equatable, CustomStringConvertible {
    /// 损坏数据的字节数。
    public let byteCount: Int
    /// 失败类别。
    public let category: ClipboardDomainCorruptionCategory
    /// 本实现期望（支持）的模式版本。
    public let expectedSchemaVersion: Int

    /// 公开构造。
    public init(
        byteCount: Int,
        category: ClipboardDomainCorruptionCategory,
        expectedSchemaVersion: Int
    ) {
        self.byteCount = byteCount
        self.category = category
        self.expectedSchemaVersion = expectedSchemaVersion
    }

    /// 映射为结构化 `PluginError`（kind: invalidState）；消息与 details
    /// 只含字节数、类别与期望模式版本，不回显任何原始内容。
    public func pluginError() -> PluginError {
        PluginError.invalidState(
            "剪贴板领域数据已损坏（类别 \(category.rawValue)，字节数 \(byteCount)），拒绝覆盖",
            details: .object([
                "byteCount": .number(.int(Int64(byteCount))),
                "category": .string(category.rawValue),
                "expectedSchemaVersion": .number(.int(Int64(expectedSchemaVersion)))
            ])
        )
    }

    public var description: String {
        "ClipboardDomainCorruptionDiagnostic(byteCount: \(byteCount), "
            + "category: \(category.rawValue), "
            + "expectedSchemaVersion: \(expectedSchemaVersion))"
    }
}

// MARK: - 标识

/// 剪贴板条目标识：非空、无空白与控制字符的稳定字符串。
public struct ClipboardEntryID: Sendable, Hashable, CustomStringConvertible {
    /// 原始标识字符串。
    public let rawValue: String

    /// 公开构造：校验后存储。
    public init(_ rawValue: String) throws {
        self.rawValue = try ClipboardDomainValidation.validatedIdentifier(
            rawValue, label: "剪贴板条目标识"
        )
    }

    public var description: String { rawValue }
}

/// 剪贴板短语集标识：非空、无空白与控制字符的稳定字符串。
public struct ClipboardPhraseSetID: Sendable, Hashable, CustomStringConvertible {
    /// 原始标识字符串。
    public let rawValue: String

    /// 公开构造：校验后存储。
    public init(_ rawValue: String) throws {
        self.rawValue = try ClipboardDomainValidation.validatedIdentifier(
            rawValue, label: "剪贴板短语集标识"
        )
    }

    public var description: String { rawValue }
}

// MARK: - 格式数据

/// 单项格式数据：统一类型标识与原始字节（多格式保真，不做编码转换）。
/// 单项字节上限在条目构造时按注入额度校验，本类型只校验标识与非空。
public struct ClipboardFormatData: Sendable, Hashable {
    /// 纯文本统一类型标识（冻结值，与剪贴板原语 plainText 同值）。
    public static let plainTextUniformTypeIdentifier = "public.utf8-plain-text"

    /// 统一类型标识字符串（UTI）。
    public let uniformTypeIdentifier: String
    /// 原始字节（非空）。
    public let data: Data

    /// 公开构造：标识须非空且不含空白/控制字符，字节须非空。
    public init(uniformTypeIdentifier: String, data: Data) throws {
        self.uniformTypeIdentifier = try ClipboardDomainValidation
            .validatedUniformTypeIdentifier(uniformTypeIdentifier)
        guard !data.isEmpty else {
            throw PluginError.invalidState("剪贴板格式数据不能为空")
        }
        self.data = data
    }

    /// 以纯文本字符串构造 UTF-8 格式数据（宿主装配与测试便捷入口）。
    public static func plainText(_ text: String) throws -> ClipboardFormatData {
        try ClipboardFormatData(
            uniformTypeIdentifier: plainTextUniformTypeIdentifier,
            data: Data(text.utf8)
        )
    }

    /// 字节数。
    public var byteCount: Int64 { Int64(data.count) }

    /// 是否文本类格式（可解码为文本供子串搜索）：已知文本标识集，
    /// 或标识以 `.text` 结尾 / 含 `plain-text` 的自定义文本格式。
    public static func isTextUniformTypeIdentifier(_ identifier: String) -> Bool {
        if textUniformTypeIdentifiers.contains(identifier) {
            return true
        }
        return identifier.hasSuffix(".text") || identifier.contains("plain-text")
    }

    /// 已知文本统一类型标识集合。
    public static let textUniformTypeIdentifiers: Set<String> = [
        "public.utf8-plain-text",
        "public.plain-text",
        "public.text",
        "public.utf16-plain-text",
        "public.utf16-text"
    ]

    /// JSON 表示（唯一序列化来源）：字节以 Base64 承载。
    var jsonRepresentation: JSONValue {
        .object([
            "data": .string(data.base64EncodedString()),
            "type": .string(uniformTypeIdentifier)
        ])
    }

    /// 从持久化 JSON 解码：键集精确匹配，Base64 必须可解码且
    /// 重新编码一致（拒绝非规范 Base64 混入）。
    static func decode(json: JSONValue) throws -> ClipboardFormatData {
        func invalidShape() -> ClipboardDomainDecodeFailure {
            .category(.invalidShape)
        }
        guard case .object(let object) = json,
            Set(object.keys) == ["data", "type"],
            case .string(let type) = object["type"],
            case .string(let base64) = object["data"],
            let data = Data(base64Encoded: base64),
            data.base64EncodedString() == base64 else {
            throw invalidShape()
        }
        do {
            return try ClipboardFormatData(uniformTypeIdentifier: type, data: data)
        } catch {
            throw invalidShape()
        }
    }
}

// MARK: - 条目

/// 剪贴板条目值类型：标识、创建/最近使用毫秒时间戳（由注入时钟
/// 产生）、按统一类型标识的格式数据集合（构造时按 UTI 排序规范化）、
/// 使用计数与总字节数。至少一项格式、同一 UTI 至多一项。
public struct ClipboardEntry: Sendable, Hashable {
    /// 条目标识。
    public let id: ClipboardEntryID
    /// 创建时刻（注入时钟毫秒，非负）。
    public let createdAtMilliseconds: Int64
    /// 最近使用时刻（注入时钟毫秒，非负且不早于创建时间）。
    public let lastUsedAtMilliseconds: Int64
    /// 格式数据集合（按 UTI 升序规范化存储，至少一项）。
    public let formats: [ClipboardFormatData]
    /// 使用计数（首次记录为 1；去重命中与显式使用时递增）。
    public let useCount: Int64

    /// 序列化键集白名单（精确集合）。
    static let serializedKeys: Set<String> = [
        "createdAtMilliseconds",
        "formats",
        "id",
        "lastUsedAtMilliseconds",
        "useCount"
    ]

    /// 公开构造：按注入额度校验单项与总字节上限；格式按 UTI 排序
    /// 规范化，同一 UTI 重复拒绝。非法结构抛 invalidState、超限抛
    /// quotaExceeded，消息与 details 不回显格式正文。
    public init(
        id: ClipboardEntryID,
        createdAtMilliseconds: Int64,
        lastUsedAtMilliseconds: Int64,
        formats: [ClipboardFormatData],
        useCount: Int64 = 1,
        limits: ClipboardDomainLimits = ClipboardDomainLimits.defaults
    ) throws {
        guard createdAtMilliseconds >= 0 else {
            throw PluginError.invalidState("剪贴板条目创建时间非法（负毫秒）")
        }
        guard lastUsedAtMilliseconds >= createdAtMilliseconds else {
            throw PluginError.invalidState("剪贴板条目最近使用时间早于创建时间")
        }
        guard useCount >= 1 else {
            throw PluginError.invalidState("剪贴板条目使用计数必须为正数")
        }
        guard !formats.isEmpty else {
            throw PluginError.invalidState("剪贴板条目至少需要一项格式数据")
        }
        let sortedFormats = formats.sorted {
            $0.uniformTypeIdentifier < $1.uniformTypeIdentifier
        }
        guard Set(sortedFormats.map(\.uniformTypeIdentifier)).count
            == sortedFormats.count else {
            throw PluginError.invalidState("剪贴板条目同一统一类型标识不能重复")
        }
        var total: Int64 = 0
        for format in sortedFormats {
            guard format.byteCount <= limits.maxFormatItemBytes else {
                throw PluginError.quotaExceeded(
                    "剪贴板单项格式字节 \(format.byteCount) 超过单项上限 "
                        + "\(limits.maxFormatItemBytes)",
                    details: .object([
                        "byteCount": .number(.int(format.byteCount)),
                        "limit": .number(.int(limits.maxFormatItemBytes))
                    ])
                )
            }
            total += format.byteCount
        }
        guard total <= limits.maxEntryBytes else {
            throw PluginError.quotaExceeded(
                "剪贴板单条目总字节 \(total) 超过单条目上限 \(limits.maxEntryBytes)",
                details: .object([
                    "byteCount": .number(.int(total)),
                    "limit": .number(.int(limits.maxEntryBytes))
                ])
            )
        }
        self.id = id
        self.createdAtMilliseconds = createdAtMilliseconds
        self.lastUsedAtMilliseconds = lastUsedAtMilliseconds
        self.formats = sortedFormats
        self.useCount = useCount
    }

    /// 总字节数（全部格式字节之和）。
    public var totalByteCount: Int64 {
        formats.reduce(Int64(0)) { $0 + $1.byteCount }
    }

    /// 内容键：格式种类与字节的确定性规范编码摘要（按 UTI 排序后
    /// StrictJSON 编码取 SHA-256）。格式输入顺序不影响结果；任一
    /// 格式字节变化都会改变内容键。
    public var contentKey: String {
        Self.contentKey(forFormats: formats)
    }

    /// 计算任意格式集合的内容键（校验同条目构造的排序口径）。
    public static func contentKey(forFormats formats: [ClipboardFormatData]) -> String {
        let sortedFormats = formats.sorted {
            $0.uniformTypeIdentifier < $1.uniformTypeIdentifier
        }
        let json: JSONValue = .object([
            "formats": .array(sortedFormats.map(\.jsonRepresentation))
        ])
        return FeatureDigest.sha256Hex(Data(StrictJSON.encode(json)))
    }

    /// 按注入额度复核单项与总字节上限（归档导入入口使用；已由
    /// 公开构造校验过的条目在额度未变时必然通过）。
    public func validateLimits(_ limits: ClipboardDomainLimits) throws {
        for format in formats where format.byteCount > limits.maxFormatItemBytes {
            throw PluginError.quotaExceeded(
                "剪贴板单项格式字节 \(format.byteCount) 超过单项上限 "
                    + "\(limits.maxFormatItemBytes)",
                details: .object([
                    "byteCount": .number(.int(format.byteCount)),
                    "limit": .number(.int(limits.maxFormatItemBytes))
                ])
            )
        }
        guard totalByteCount <= limits.maxEntryBytes else {
            throw PluginError.quotaExceeded(
                "剪贴板单条目总字节 \(totalByteCount) 超过单条目上限 "
                    + "\(limits.maxEntryBytes)",
                details: .object([
                    "byteCount": .number(.int(totalByteCount)),
                    "limit": .number(.int(limits.maxEntryBytes))
                ])
            )
        }
    }

    /// 标记使用：最近使用刷新为注入时钟读数、使用计数递增，返回新值。
    public func markingUsed(atMilliseconds now: Int64) throws -> ClipboardEntry {
        guard now >= createdAtMilliseconds else {
            throw PluginError.invalidState(
                "剪贴板条目使用时间早于创建时间（注入时钟读数非法）"
            )
        }
        guard useCount < Int64.max else {
            throw PluginError.invalidState("剪贴板条目使用计数已达上限")
        }
        return try ClipboardEntry(
            id: id,
            createdAtMilliseconds: createdAtMilliseconds,
            lastUsedAtMilliseconds: now,
            formats: formats,
            useCount: useCount + 1,
            limits: .structuralOnly
        )
    }

    /// 文本格式解码内容（供子串搜索）：UTF-16 类按 UTF-16 解码，
    /// 其余文本类按 UTF-8 解码；不可解码的格式跳过。
    public var textContents: [String] {
        formats.compactMap { format in
            Self.decodedText(
                uniformTypeIdentifier: format.uniformTypeIdentifier,
                data: format.data
            )
        }
    }

    static func decodedText(uniformTypeIdentifier: String, data: Data) -> String? {
        guard ClipboardFormatData.isTextUniformTypeIdentifier(uniformTypeIdentifier) else {
            return nil
        }
        if uniformTypeIdentifier.contains("utf16") {
            for encoding in [String.Encoding.utf16LittleEndian,
                             String.Encoding.utf16BigEndian,
                             String.Encoding.utf16] {
                if let text = String(data: data, encoding: encoding) {
                    return text
                }
            }
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    /// JSON 表示（唯一序列化来源）。
    var jsonRepresentation: JSONValue {
        .object([
            "createdAtMilliseconds": .number(.int(createdAtMilliseconds)),
            "formats": .array(formats.map(\.jsonRepresentation)),
            "id": .string(id.rawValue),
            "lastUsedAtMilliseconds": .number(.int(lastUsedAtMilliseconds)),
            "useCount": .number(.int(useCount))
        ])
    }

    /// 从持久化 JSON 解码：键集精确匹配，字段经公开构造复核
    /// （字节上限以结构额度复核，存储容量在写入/归档入口治理）。
    static func decode(json: JSONValue) throws -> ClipboardEntry {
        func invalidShape() -> ClipboardDomainDecodeFailure {
            .category(.invalidShape)
        }
        guard case .object(let object) = json,
            Set(object.keys) == serializedKeys,
            case .string(let idRaw) = object["id"],
            let id = try? ClipboardEntryID(idRaw),
            case .number(let createdNumber) = object["createdAtMilliseconds"],
            let createdAtMilliseconds = createdNumber.intValue,
            case .number(let lastUsedNumber) = object["lastUsedAtMilliseconds"],
            let lastUsedAtMilliseconds = lastUsedNumber.intValue,
            case .number(let useCountNumber) = object["useCount"],
            let useCount = useCountNumber.intValue,
            case .array(let formatElements) = object["formats"] else {
            throw invalidShape()
        }
        var formats: [ClipboardFormatData] = []
        formats.reserveCapacity(formatElements.count)
        for element in formatElements {
            do {
                formats.append(try ClipboardFormatData.decode(json: element))
            } catch {
                throw invalidShape()
            }
        }
        do {
            return try ClipboardEntry(
                id: id,
                createdAtMilliseconds: createdAtMilliseconds,
                lastUsedAtMilliseconds: lastUsedAtMilliseconds,
                formats: formats,
                useCount: useCount,
                limits: .structuralOnly
            )
        } catch {
            throw invalidShape()
        }
    }
}

// MARK: - 短语与短语集

/// 剪贴板短语：触发词（构造时去除首尾空白）与候选值集合
/// （非空、每项非空字符串）。
public struct ClipboardPhrase: Sendable, Hashable {
    /// 触发词（已去除首尾空白，非空）。
    public let trigger: String
    /// 候选值集合（非空）。
    public let values: [String]

    /// 序列化键集白名单（精确集合）。
    static let serializedKeys: Set<String> = ["trigger", "values"]

    /// 公开构造：触发词去首尾空白后非空，值集合非空且每项非空。
    public init(trigger: String, values: [String]) throws {
        let normalizedTrigger = trigger.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !normalizedTrigger.isEmpty else {
            throw PluginError.invalidState("剪贴板短语触发词不能为空")
        }
        guard !values.isEmpty else {
            throw PluginError.invalidState("剪贴板短语值集合不能为空")
        }
        guard values.allSatisfy({ !$0.isEmpty }) else {
            throw PluginError.invalidState("剪贴板短语值不能为空字符串")
        }
        self.trigger = normalizedTrigger
        self.values = values
    }

    /// 归一化触发词（大小写不敏感比较键；触发词已去首尾空白）。
    var normalizedTrigger: String {
        trigger.lowercased()
    }

    /// JSON 表示（唯一序列化来源）。
    var jsonRepresentation: JSONValue {
        .object([
            "trigger": .string(trigger),
            "values": .array(values.map { JSONValue.string($0) })
        ])
    }

    /// 从持久化 JSON 解码：键集精确匹配并经公开构造复核。
    static func decode(json: JSONValue) throws -> ClipboardPhrase {
        func invalidShape() -> ClipboardDomainDecodeFailure {
            .category(.invalidShape)
        }
        guard case .object(let object) = json,
            Set(object.keys) == serializedKeys,
            case .string(let trigger) = object["trigger"],
            case .array(let valueElements) = object["values"] else {
            throw invalidShape()
        }
        var values: [String] = []
        values.reserveCapacity(valueElements.count)
        for element in valueElements {
            guard case .string(let value) = element else {
                throw invalidShape()
            }
            values.append(value)
        }
        do {
            return try ClipboardPhrase(trigger: trigger, values: values)
        } catch {
            throw invalidShape()
        }
    }
}

/// 剪贴板短语集：标识、名称（去首尾空白，非空）与短语列表，
/// 集合内触发词唯一（去空白、大小写不敏感）。
public struct ClipboardPhraseSet: Sendable, Hashable {
    /// 短语集标识。
    public let id: ClipboardPhraseSetID
    /// 短语集名称（已去除首尾空白，非空）。
    public let name: String
    /// 短语列表（保持给定顺序触发匹配按序返回）。
    public let phrases: [ClipboardPhrase]

    /// 序列化键集白名单（精确集合）。
    static let serializedKeys: Set<String> = ["id", "name", "phrases"]

    /// 公开构造：名称非空，集合内触发词唯一。
    public init(id: ClipboardPhraseSetID, name: String, phrases: [ClipboardPhrase]) throws {
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedName.isEmpty else {
            throw PluginError.invalidState("剪贴板短语集名称不能为空")
        }
        var seenTriggers = Set<String>()
        for phrase in phrases {
            guard seenTriggers.insert(phrase.normalizedTrigger).inserted else {
                throw PluginError.invalidState(
                    "剪贴板短语集内触发词重复",
                    details: .object([
                        "trigger": .string(phrase.trigger)
                    ])
                )
            }
        }
        self.id = id
        self.name = normalizedName
        self.phrases = phrases
    }

    /// JSON 表示（唯一序列化来源）。
    var jsonRepresentation: JSONValue {
        .object([
            "id": .string(id.rawValue),
            "name": .string(name),
            "phrases": .array(phrases.map(\.jsonRepresentation))
        ])
    }

    /// 从持久化 JSON 解码：键集精确匹配并经公开构造复核
    /// （含集合内触发词唯一性）。
    static func decode(json: JSONValue) throws -> ClipboardPhraseSet {
        func invalidShape() -> ClipboardDomainDecodeFailure {
            .category(.invalidShape)
        }
        guard case .object(let object) = json,
            Set(object.keys) == serializedKeys,
            case .string(let idRaw) = object["id"],
            let id = try? ClipboardPhraseSetID(idRaw),
            case .string(let name) = object["name"],
            case .array(let phraseElements) = object["phrases"] else {
            throw invalidShape()
        }
        var phrases: [ClipboardPhrase] = []
        phrases.reserveCapacity(phraseElements.count)
        var seenTriggers = Set<String>()
        for element in phraseElements {
            do {
                phrases.append(try ClipboardPhrase.decode(json: element))
            } catch let failure as ClipboardDomainDecodeFailure {
                throw failure
            } catch {
                throw invalidShape()
            }
            guard seenTriggers.insert(phrases[phrases.count - 1].normalizedTrigger).inserted else {
                throw ClipboardDomainDecodeFailure.category(.duplicatePhraseTrigger)
            }
        }
        do {
            return try ClipboardPhraseSet(id: id, name: name, phrases: phrases)
        } catch {
            throw invalidShape()
        }
    }
}

// MARK: - 操作结果与统计

/// 记录条目的结果：是否新增、被淘汰条目可观测。
/// 去重命中时 `isNewEntry` 为 false，条目为已刷新最近使用与
/// 使用计数的既有条目（标识不变）。
public struct ClipboardRecordResult: Sendable, Equatable {
    /// 落库条目（新增时为新条目，去重命中时为刷新后的既有条目）。
    public let entry: ClipboardEntry
    /// 是否为本次新增（false 表示内容去重命中）。
    public let isNewEntry: Bool
    /// 本次容量治理淘汰的条目标识（按淘汰顺序）。
    public let evictedEntryIDs: [ClipboardEntryID]

    /// 公开构造。
    public init(
        entry: ClipboardEntry,
        isNewEntry: Bool,
        evictedEntryIDs: [ClipboardEntryID]
    ) {
        self.entry = entry
        self.isNewEntry = isNewEntry
        self.evictedEntryIDs = evictedEntryIDs
    }

    /// 淘汰条目数。
    public var evictedEntryCount: Int { evictedEntryIDs.count }
}

/// 短语触发匹配结果：命中的短语集标识与短语。
public struct ClipboardPhraseMatch: Sendable, Equatable {
    /// 命中短语所属短语集标识。
    public let phraseSetID: ClipboardPhraseSetID
    /// 命中的短语。
    public let phrase: ClipboardPhrase

    /// 公开构造。
    public init(phraseSetID: ClipboardPhraseSetID, phrase: ClipboardPhrase) {
        self.phraseSetID = phraseSetID
        self.phrase = phrase
    }
}

/// 剪贴板存储统计快照。
public struct ClipboardStoreStatistics: Sendable, Equatable {
    /// 条目数。
    public let entryCount: Int
    /// 全部条目字节总和。
    public let totalByteCount: Int64
    /// 短语集数。
    public let phraseSetCount: Int

    /// 公开构造。
    public init(entryCount: Int, totalByteCount: Int64, phraseSetCount: Int) {
        self.entryCount = entryCount
        self.totalByteCount = totalByteCount
        self.phraseSetCount = phraseSetCount
    }
}

/// 归档导入模式：整替以归档内容整体替换当前数据；合并按内容键
/// 去重并入当前数据（新增计数在结果中可观测）。
public enum ClipboardArchiveImportMode: Sendable, Hashable {
    /// 整份替换。
    case replace
    /// 合并（按内容键去重）。
    case merge
}

/// 归档导入结果。
public struct ClipboardArchiveImportResult: Sendable, Equatable {
    /// 本次导入模式。
    public let mode: ClipboardArchiveImportMode
    /// 新增条目数（整替时为归档条目数；合并时为去重后新增数，
    /// 不含容量淘汰影响）。
    public let addedEntryCount: Int
    /// 合并模式下因内容键重复跳过的条目数（整替时恒为 0）。
    public let skippedDuplicateEntryCount: Int
    /// 本次容量治理淘汰条目数。
    public let evictedEntryCount: Int
    /// 导入后条目总数。
    public let entryCount: Int
    /// 导入后短语集总数。
    public let phraseSetCount: Int

    /// 公开构造。
    public init(
        mode: ClipboardArchiveImportMode,
        addedEntryCount: Int,
        skippedDuplicateEntryCount: Int,
        evictedEntryCount: Int,
        entryCount: Int,
        phraseSetCount: Int
    ) {
        self.mode = mode
        self.addedEntryCount = addedEntryCount
        self.skippedDuplicateEntryCount = skippedDuplicateEntryCount
        self.evictedEntryCount = evictedEntryCount
        self.entryCount = entryCount
        self.phraseSetCount = phraseSetCount
    }
}
