//
// ProviderCatalog.swift
// MacTool 插件平台 · ServiceContracts 模块 · ProviderCatalog（T29-04）
//
// 冻结 Provider 交付名单（docs/plugin-implementation-tasks.md T29-04、
// T51/T52/T53、T55；docs/plugin-architecture.md 第 7 节）：
// - 首批 T51/T52/T53 各选定一个实现先行交付，其余按现有仓库能力
//   （OCR 8 类、翻译 7 类、上传 5 类）逐个冻结为 T55-01 起的扩展；
// - 每项含唯一 ProviderID、所属服务契约、支持版本范围、是否本地
//   优先（`isLocalFirst`）、声明能力与测试账户夹具说明；
// - 夹具说明只含假端点占位（`.invalid` / localhost）与配置提示，
//   绝不含真实密钥或明文 Token（构造与解码均拒绝疑似凭据文本）。
//
// swiftlint:disable force_try
// 理由：冻结名单与条目辅助仅以已核对字面量构造，目录校验测试覆盖结果。

import CoreTypes
import Foundation

/// 交付阶段：首批（T51/T52/T53）或后续扩展（T55-01+）。
public enum ProviderDeliveryPhase: String, Sendable, Codable, Hashable, CaseIterable {
    case firstBatch
    case extensionBatch
}

/// Provider 目录校验错误。
public enum ProviderCatalogError: Error, Equatable, Sendable {
    /// ProviderID 重复（携带重复的 rawValue）。
    case duplicateProviderID(String)
    /// 契约 ID 不在冻结三契约内，或版本与冻结版本不一致。
    case unknownOrMismatchedContract(contractID: String, version: String)
    /// 目录未覆盖全部三类契约（携带缺失契约 rawValue）。
    case missingContractCoverage(String)
    /// 版本范围未包含契约版本，或未钉在同一主版本（命中下一主版本）。
    case invalidVersionRange(description: String)
    /// 声明能力为空或重复。
    case invalidCapabilities
    /// 显示名为空或超长。
    case invalidDisplayName(String)
    /// 交付任务编号非法（须 T51/T52/T53 或 T55-NN 形式）。
    case invalidDeliveryTaskID(String)
    /// 测试夹具说明非法（假端点不合规或提示为空/超长）。
    case invalidTestFixtureGuide(field: String)
    /// 夹具说明疑似包含明文凭据（Bearer/密钥赋值/私钥头等）。
    case suspectedSecretInFixtureGuide(field: String)
}

/// 测试账户夹具说明：只含夹具名、假端点占位与账户配置提示。
public struct TestAccountFixtureGuide: Sendable, Hashable, Codable {
    /// 测试夹具名称（如 `fixture-ocr-apple-vision`）。
    public let fixtureName: String
    /// 假端点占位：host 必须为 `.invalid` 或 localhost，禁止真实端点
    /// 与内嵌用户信息（`user@host`）。
    public let fakeEndpoint: String
    /// 账户配置提示：说明在测试中如何选用假账户配置；≤ 256 码点。
    public let configurationHint: String

    public init(fixtureName: String, fakeEndpoint: String, configurationHint: String) throws {
        try Self.validate(
            fixtureName: fixtureName, fakeEndpoint: fakeEndpoint,
            configurationHint: configurationHint
        )
        self.fixtureName = fixtureName
        self.fakeEndpoint = fakeEndpoint
        self.configurationHint = configurationHint
    }

    static func validate(
        fixtureName: String, fakeEndpoint: String, configurationHint: String
    ) throws {
        for (field, value) in [("fixtureName", fixtureName), ("configurationHint", configurationHint)]
        where containsSuspectedSecret(value) {
            throw ProviderCatalogError.suspectedSecretInFixtureGuide(field: field)
        }
        guard !fixtureName.isEmpty, fixtureName.unicodeScalars.count <= 128,
            !fixtureName.contains(where: { $0 == " " || $0 == "\t" || $0 == "\n" })
        else { throw ProviderCatalogError.invalidTestFixtureGuide(field: "fixtureName") }
        guard !configurationHint.isEmpty,
            configurationHint.unicodeScalars.count <= 256
        else { throw ProviderCatalogError.invalidTestFixtureGuide(field: "configurationHint") }
        guard isFakeEndpoint(fakeEndpoint) else {
            throw ProviderCatalogError.invalidTestFixtureGuide(field: "fakeEndpoint")
        }
        if containsSuspectedSecret(fakeEndpoint) {
            throw ProviderCatalogError.suspectedSecretInFixtureGuide(field: "fakeEndpoint")
        }
    }

    /// 假端点判定：可解析为带 scheme 与 host 的 URL，host 以
    /// `.invalid` 结尾或为 localhost，且不含 `@`（用户信息）。
    static func isFakeEndpoint(_ value: String) -> Bool {
        guard !value.isEmpty, !value.contains("@"),
            let url = URL(string: value), let host = url.host, !host.isEmpty,
            url.scheme == "https" || url.scheme == "http"
        else { return false }
        let lowered = host.lowercased()
        return lowered.hasSuffix(".invalid") || lowered == "localhost" || lowered == "127.0.0.1"
    }

    /// 明文凭据疑似模式（大小写不敏感子串）：命中即拒绝整份说明。
    static func containsSuspectedSecret(_ value: String) -> Bool {
        let lowered = value.lowercased()
        let forbidden = [
            "bearer ", "sk-", "akia", "-----begin", "private key",
            "apikey=", "api_key=", "api-key=", "secret=", "secretkey=",
            "accesskey=", "access_key=", "token=", "password=", "passwd=",
            "authorization:", "accesskeysecret"
        ]
        return forbidden.contains { lowered.contains($0) }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fixtureName = try container.decode(String.self, forKey: .fixtureName)
        let fakeEndpoint = try container.decode(String.self, forKey: .fakeEndpoint)
        let configurationHint = try container.decode(String.self, forKey: .configurationHint)
        do {
            try Self.validate(
                fixtureName: fixtureName, fakeEndpoint: fakeEndpoint,
                configurationHint: configurationHint
            )
        } catch let error as ProviderCatalogError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "TestAccountFixtureGuide 被拒绝：\(error)"
            ))
        }
        self.fixtureName = fixtureName
        self.fakeEndpoint = fakeEndpoint
        self.configurationHint = configurationHint
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(fixtureName, forKey: .fixtureName)
        try container.encode(fakeEndpoint, forKey: .fakeEndpoint)
        try container.encode(configurationHint, forKey: .configurationHint)
    }

    enum CodingKeys: String, CodingKey {
        case fixtureName, fakeEndpoint, configurationHint
    }
}

/// 冻结三契约的 (ID, 版本) 对照：目录条目必须与之相符。
enum FrozenContractVersions {
    static let known: [(id: ServiceContractID, version: SemanticVersion)] = [
        (OCRServiceContract.contractID, OCRServiceContract.contractVersion),
        (TranslationServiceContract.contractID, TranslationServiceContract.contractVersion),
        (UploadServiceContract.contractID, UploadServiceContract.contractVersion)
    ]

    static func version(for contractID: ServiceContractID) -> SemanticVersion? {
        known.first { $0.id == contractID }?.version
    }
}

/// Provider 目录条目：一个实现对一个冻结契约的交付冻结。
public struct ProviderCatalogEntry: Sendable, Hashable, Codable {
    /// 显示名（如 "Apple Vision OCR（本地）"），≤ 64 码点。
    public let displayName: String
    /// 唯一 Provider ID（命名空间规则）。
    public let providerID: ProviderID
    /// 所属服务契约 ID（须为冻结三契约之一）。
    public let contractID: ServiceContractID
    /// 该实现支持的精确契约版本（须与冻结版本一致）。
    public let contractVersion: SemanticVersion
    /// 支持的版本范围：须包含契约版本且钉在同一主版本内。
    public let supportedVersionRange: VersionRange
    /// 是否本地优先：true 表示本地实现或仅发往 loopback（如 Apple
    /// Vision、Apple Translation、Ollama 本地端点）。
    public let isLocalFirst: Bool
    /// 声明能力清单：非空、互不重复。
    public let declaredCapabilities: [CapabilityID]
    /// 交付阶段与任务编号（T51/T52/T53 或 T55-NN）。
    public let deliveryPhase: ProviderDeliveryPhase
    public let deliveryTaskID: String
    /// 测试账户夹具说明（假端点，无真实凭据）。
    public let testAccountFixtureGuide: TestAccountFixtureGuide

    public init(
        displayName: String,
        providerID: ProviderID,
        contractID: ServiceContractID,
        contractVersion: SemanticVersion,
        supportedVersionRange: VersionRange,
        isLocalFirst: Bool,
        declaredCapabilities: [CapabilityID],
        deliveryPhase: ProviderDeliveryPhase,
        deliveryTaskID: String,
        testAccountFixtureGuide: TestAccountFixtureGuide
    ) throws {
        try Self.validate(
            displayName: displayName, contractID: contractID,
            contractVersion: contractVersion,
            supportedVersionRange: supportedVersionRange,
            declaredCapabilities: declaredCapabilities,
            deliveryPhase: deliveryPhase, deliveryTaskID: deliveryTaskID
        )
        self.displayName = displayName
        self.providerID = providerID
        self.contractID = contractID
        self.contractVersion = contractVersion
        self.supportedVersionRange = supportedVersionRange
        self.isLocalFirst = isLocalFirst
        self.declaredCapabilities = declaredCapabilities
        self.deliveryPhase = deliveryPhase
        self.deliveryTaskID = deliveryTaskID
        self.testAccountFixtureGuide = testAccountFixtureGuide
    }

    static func validate(
        displayName: String, contractID: ServiceContractID,
        contractVersion: SemanticVersion, supportedVersionRange: VersionRange,
        declaredCapabilities: [CapabilityID],
        deliveryPhase: ProviderDeliveryPhase, deliveryTaskID: String
    ) throws {
        guard !displayName.isEmpty, displayName.unicodeScalars.count <= 64 else {
            throw ProviderCatalogError.invalidDisplayName(displayName)
        }
        guard let frozen = FrozenContractVersions.version(for: contractID),
            frozen == contractVersion
        else {
            throw ProviderCatalogError.unknownOrMismatchedContract(
                contractID: contractID.rawValue, version: contractVersion.description)
        }
        guard contractVersion.major < Int.max,
            let nextMajor = try? SemanticVersion(
                major: contractVersion.major + 1, minor: 0, patch: 0),
            supportedVersionRange.contains(contractVersion),
            !supportedVersionRange.contains(nextMajor)
        else {
            throw ProviderCatalogError.invalidVersionRange(
                description: supportedVersionRange.description)
        }
        guard !declaredCapabilities.isEmpty,
            Set(declaredCapabilities).count == declaredCapabilities.count
        else { throw ProviderCatalogError.invalidCapabilities }
        guard isValidDeliveryTaskID(deliveryTaskID, phase: deliveryPhase) else {
            throw ProviderCatalogError.invalidDeliveryTaskID(deliveryTaskID)
        }
    }

    static func isValidDeliveryTaskID(_ taskID: String, phase: ProviderDeliveryPhase) -> Bool {
        switch phase {
        case .firstBatch:
            return ["T51", "T52", "T53"].contains(taskID)
        case .extensionBatch:
            guard taskID.hasPrefix("T55-") else { return false }
            let suffix = taskID.dropFirst(4)
            return !suffix.isEmpty && suffix.allSatisfy({ $0.isASCII && $0.isNumber })
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let displayName = try container.decode(String.self, forKey: .displayName)
        let providerID = try container.decode(ProviderID.self, forKey: .providerID)
        let contractID = try container.decode(ServiceContractID.self, forKey: .contractID)
        let contractVersion = try container.decode(SemanticVersion.self, forKey: .contractVersion)
        let supportedVersionRange = try container.decode(
            VersionRange.self, forKey: .supportedVersionRange)
        let isLocalFirst = try container.decode(Bool.self, forKey: .isLocalFirst)
        let declaredCapabilities = try container.decode(
            [CapabilityID].self, forKey: .declaredCapabilities)
        let deliveryPhase = try container.decode(
            ProviderDeliveryPhase.self, forKey: .deliveryPhase)
        let deliveryTaskID = try container.decode(String.self, forKey: .deliveryTaskID)
        let guide = try container.decode(
            TestAccountFixtureGuide.self, forKey: .testAccountFixtureGuide)
        do {
            try Self.validate(
                displayName: displayName, contractID: contractID,
                contractVersion: contractVersion,
                supportedVersionRange: supportedVersionRange,
                declaredCapabilities: declaredCapabilities,
                deliveryPhase: deliveryPhase, deliveryTaskID: deliveryTaskID
            )
        } catch let error as ProviderCatalogError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "ProviderCatalogEntry 被拒绝：\(error)"
            ))
        }
        self.displayName = displayName
        self.providerID = providerID
        self.contractID = contractID
        self.contractVersion = contractVersion
        self.supportedVersionRange = supportedVersionRange
        self.isLocalFirst = isLocalFirst
        self.declaredCapabilities = declaredCapabilities
        self.deliveryPhase = deliveryPhase
        self.deliveryTaskID = deliveryTaskID
        self.testAccountFixtureGuide = guide
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(displayName, forKey: .displayName)
        try container.encode(providerID, forKey: .providerID)
        try container.encode(contractID, forKey: .contractID)
        try container.encode(contractVersion, forKey: .contractVersion)
        try container.encode(supportedVersionRange, forKey: .supportedVersionRange)
        try container.encode(isLocalFirst, forKey: .isLocalFirst)
        try container.encode(declaredCapabilities, forKey: .declaredCapabilities)
        try container.encode(deliveryPhase, forKey: .deliveryPhase)
        try container.encode(deliveryTaskID, forKey: .deliveryTaskID)
        try container.encode(testAccountFixtureGuide, forKey: .testAccountFixtureGuide)
    }

    enum CodingKeys: String, CodingKey {
        case displayName, providerID, contractID, contractVersion
        case supportedVersionRange, isLocalFirst, declaredCapabilities
        case deliveryPhase, deliveryTaskID, testAccountFixtureGuide
    }
}

/// 冻结交付名单：构造即校验唯一性与三契约覆盖。
public struct FrozenServiceProviderList: Sendable, Hashable, Codable {
    public let entries: [ProviderCatalogEntry]

    public init(entries: [ProviderCatalogEntry]) throws {
        try Self.validate(entries)
        self.entries = entries
    }

    static func validate(_ entries: [ProviderCatalogEntry]) throws {
        var seen = Set<ProviderID>()
        for entry in entries where !seen.insert(entry.providerID).inserted {
            throw ProviderCatalogError.duplicateProviderID(entry.providerID.rawValue)
        }
        for known in FrozenContractVersions.known
        where !entries.contains(where: { $0.contractID == known.id }) {
            throw ProviderCatalogError.missingContractCoverage(known.id.rawValue)
        }
        // 每条条目的契约/版本/范围已由条目构造校验；此处复核任务编号阶段一致性由条目保证。
    }

    /// 首批交付条目（T51/T52/T53）。
    public var firstBatchEntries: [ProviderCatalogEntry] {
        entries.filter { $0.deliveryPhase == .firstBatch }
    }

    /// 后续扩展条目（T55-01+）。
    public var extensionEntries: [ProviderCatalogEntry] {
        entries.filter { $0.deliveryPhase == .extensionBatch }
    }

    public func entries(for contractID: ServiceContractID) -> [ProviderCatalogEntry] {
        entries.filter { $0.contractID == contractID }
    }

    public func entry(providerID: ProviderID) -> ProviderCatalogEntry? {
        entries.first { $0.providerID == providerID }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let entries = try container.decode([ProviderCatalogEntry].self, forKey: .entries)
        do {
            try Self.validate(entries)
        } catch let error as ProviderCatalogError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "FrozenServiceProviderList 被拒绝：\(error)"
            ))
        }
        self.entries = entries
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(entries, forKey: .entries)
    }

    enum CodingKeys: String, CodingKey { case entries }

    // MARK: 冻结名单

    /// 冻结名单（T29-04）：首批 3 项 + 扩展 17 项，共 20 项。
    /// 顺序：先首批（OCR/翻译/上传各一），再扩展按 OCR、翻译、上传分组，
    /// 任务编号 T55-01 起连续递增。
    public static let frozen: FrozenServiceProviderList = makeFrozenList()

    private static func makeFrozenList() -> FrozenServiceProviderList {
        // 字面量均经条目校验；try! 仅用于本文件已核对的常量（与契约常量一致）。
        try! FrozenServiceProviderList(entries:
            makeFirstBatchEntries() + makeOCRExtensionEntries()
                + makeTranslationExtensionEntries() + makeUploadExtensionEntries())
    }

    /// 冻结名单首批条目（T51/T52/T53，顺序即契约组序）。
    private static func makeFirstBatchEntries() -> [ProviderCatalogEntry] {
        return [
            // 首批 T51：Apple Vision 本地 OCR。
            makeEntry(draft: EntryDraft(
                displayName: "Apple Vision OCR（本地）",
                providerRaw: "mactool.provider.ocr.apple-vision",
                contract: OCRServiceContract.self,
                isLocalFirst: true,
                capabilities: ["vision.recognize"],
                phase: .firstBatch, taskID: "T51",
                fixtureName: "fixture-ocr-apple-vision",
                fakeEndpoint: "https://ocr-apple-vision.example.invalid/v1",
                hint: "本地识别，无需账户配置；测试选用假图像夹具即可。"
            )),
            // 首批 T52：Apple Translation 本地翻译。
            makeEntry(draft: EntryDraft(
                displayName: "Apple Translation（本地）",
                providerRaw: "mactool.provider.translation.apple",
                contract: TranslationServiceContract.self,
                isLocalFirst: true,
                capabilities: ["translation.translate"],
                phase: .firstBatch, taskID: "T52",
                fixtureName: "fixture-translation-apple",
                fakeEndpoint: "https://translation-apple.example.invalid/v1",
                hint: "系统本地翻译，无需账户密钥；测试选用假文本夹具即可。"
            )),
            // 首批 T53：Amazon S3 上传。
            makeEntry(draft: EntryDraft(
                displayName: "Amazon S3 上传",
                providerRaw: "mactool.provider.upload.amazon-s3",
                contract: UploadServiceContract.self,
                isLocalFirst: false,
                capabilities: ["network.egress", "storage.write"],
                phase: .firstBatch, taskID: "T53",
                fixtureName: "fixture-upload-amazon-s3",
                fakeEndpoint: "https://s3.example.invalid/bucket-mactool-test",
                hint: "测试账户经凭据设施注入假配置值，请求只携带账户引用。"
            ))
        ]
    }

    /// 冻结名单扩展条目 OCR 组（T55-01..T55-07，任务编号序）。
    private static func makeOCRExtensionEntries() -> [ProviderCatalogEntry] {
        return [
            // 扩展 T55-01：百度 OCR。
            makeEntry(draft: EntryDraft(
                displayName: "百度 OCR",
                providerRaw: "mactool.provider.ocr.baidu",
                contract: OCRServiceContract.self,
                isLocalFirst: false,
                capabilities: ["network.egress", "ocr.recognize"],
                phase: .extensionBatch, taskID: "T55-01",
                fixtureName: "fixture-ocr-baidu",
                fakeEndpoint: "https://ocr-baidu.example.invalid/v1",
                hint: "测试账户经凭据设施注入假配置值，请求只携带账户引用。"
            )),
            // 扩展 T55-02：腾讯云 OCR。
            makeEntry(draft: EntryDraft(
                displayName: "腾讯云 OCR",
                providerRaw: "mactool.provider.ocr.tencent",
                contract: OCRServiceContract.self,
                isLocalFirst: false,
                capabilities: ["network.egress", "ocr.recognize"],
                phase: .extensionBatch, taskID: "T55-02",
                fixtureName: "fixture-ocr-tencent",
                fakeEndpoint: "https://ocr-tencent.example.invalid/v1",
                hint: "测试账户经凭据设施注入假配置值，请求只携带账户引用。"
            )),
            // 扩展 T55-03：Google Cloud Vision OCR。
            makeEntry(draft: EntryDraft(
                displayName: "Google Cloud Vision OCR",
                providerRaw: "mactool.provider.ocr.google-vision",
                contract: OCRServiceContract.self,
                isLocalFirst: false,
                capabilities: ["network.egress", "ocr.recognize"],
                phase: .extensionBatch, taskID: "T55-03",
                fixtureName: "fixture-ocr-google-vision",
                fakeEndpoint: "https://ocr-google.example.invalid/v1",
                hint: "测试账户经凭据设施注入假配置值，请求只携带账户引用。"
            )),
            // 扩展 T55-04：Azure AI Vision OCR。
            makeEntry(draft: EntryDraft(
                displayName: "Azure AI Vision OCR",
                providerRaw: "mactool.provider.ocr.azure-vision",
                contract: OCRServiceContract.self,
                isLocalFirst: false,
                capabilities: ["network.egress", "ocr.recognize"],
                phase: .extensionBatch, taskID: "T55-04",
                fixtureName: "fixture-ocr-azure-vision",
                fakeEndpoint: "https://ocr-azure.example.invalid/v1",
                hint: "测试账户经凭据设施注入假配置值，请求只携带账户引用。"
            )),
            // 扩展 T55-05：OCR.space。
            makeEntry(draft: EntryDraft(
                displayName: "OCR.space",
                providerRaw: "mactool.provider.ocr.ocrspace",
                contract: OCRServiceContract.self,
                isLocalFirst: false,
                capabilities: ["network.egress", "ocr.recognize"],
                phase: .extensionBatch, taskID: "T55-05",
                fixtureName: "fixture-ocr-ocrspace",
                fakeEndpoint: "https://ocr-ocrspace.example.invalid/v1",
                hint: "测试账户经凭据设施注入假配置值，请求只携带账户引用。"
            )),
            // 扩展 T55-06：OpenAI 兼容视觉 OCR。
            makeEntry(draft: EntryDraft(
                displayName: "OpenAI 兼容视觉 OCR",
                providerRaw: "mactool.provider.ocr.openai-compatible",
                contract: OCRServiceContract.self,
                isLocalFirst: false,
                capabilities: ["network.egress", "ocr.recognize"],
                phase: .extensionBatch, taskID: "T55-06",
                fixtureName: "fixture-ocr-openai-compatible",
                fakeEndpoint: "https://ocr-openai-compatible.example.invalid/v1",
                hint: "测试以假端点与假账户配置运行，凭据由凭据设施注入。"
            )),
            // 扩展 T55-07：Ollama 本地视觉 OCR。
            makeEntry(draft: EntryDraft(
                displayName: "Ollama 本地视觉 OCR",
                providerRaw: "mactool.provider.ocr.ollama",
                contract: OCRServiceContract.self,
                isLocalFirst: true,
                capabilities: ["network.egress", "ocr.recognize"],
                phase: .extensionBatch, taskID: "T55-07",
                fixtureName: "fixture-ocr-ollama",
                fakeEndpoint: "http://localhost:11434/api/chat",
                hint: "本地模型端点，无需云账户；测试可用假本地服务替代。"
            ))
        ]
    }

    /// 冻结名单扩展条目翻译组（T55-08..T55-13，任务编号序）。
    private static func makeTranslationExtensionEntries() -> [ProviderCatalogEntry] {
        return [
            // 扩展 T55-08：DeepL 翻译。
            makeEntry(draft: EntryDraft(
                displayName: "DeepL 翻译",
                providerRaw: "mactool.provider.translation.deepl",
                contract: TranslationServiceContract.self,
                isLocalFirst: false,
                capabilities: ["network.egress", "translation.translate"],
                phase: .extensionBatch, taskID: "T55-08",
                fixtureName: "fixture-translation-deepl",
                fakeEndpoint: "https://translation-deepl.example.invalid/v2",
                hint: "测试账户经凭据设施注入假配置值，请求只携带账户引用。"
            )),
            // 扩展 T55-09：DeepLX 翻译（可自托管）。
            makeEntry(draft: EntryDraft(
                displayName: "DeepLX 翻译",
                providerRaw: "mactool.provider.translation.deeplx",
                contract: TranslationServiceContract.self,
                isLocalFirst: false,
                capabilities: ["network.egress", "translation.translate"],
                phase: .extensionBatch, taskID: "T55-09",
                fixtureName: "fixture-translation-deeplx",
                fakeEndpoint: "https://translation-deeplx.example.invalid/translate",
                hint: "测试账户经凭据设施注入假配置值，请求只携带账户引用。"
            )),
            // 扩展 T55-10：OpenAI 翻译。
            makeEntry(draft: EntryDraft(
                displayName: "OpenAI 翻译",
                providerRaw: "mactool.provider.translation.openai",
                contract: TranslationServiceContract.self,
                isLocalFirst: false,
                capabilities: ["network.egress", "translation.translate"],
                phase: .extensionBatch, taskID: "T55-10",
                fixtureName: "fixture-translation-openai",
                fakeEndpoint: "https://translation-openai.example.invalid/v1",
                hint: "测试以假端点与假账户配置运行，凭据由凭据设施注入。"
            )),
            // 扩展 T55-11：DeepSeek 翻译。
            makeEntry(draft: EntryDraft(
                displayName: "DeepSeek 翻译",
                providerRaw: "mactool.provider.translation.deepseek",
                contract: TranslationServiceContract.self,
                isLocalFirst: false,
                capabilities: ["network.egress", "translation.translate"],
                phase: .extensionBatch, taskID: "T55-11",
                fixtureName: "fixture-translation-deepseek",
                fakeEndpoint: "https://translation-deepseek.example.invalid/v1",
                hint: "测试以假端点与假账户配置运行，凭据由凭据设施注入。"
            )),
            // 扩展 T55-12：Claude 翻译。
            makeEntry(draft: EntryDraft(
                displayName: "Claude 翻译",
                providerRaw: "mactool.provider.translation.claude",
                contract: TranslationServiceContract.self,
                isLocalFirst: false,
                capabilities: ["network.egress", "translation.translate"],
                phase: .extensionBatch, taskID: "T55-12",
                fixtureName: "fixture-translation-claude",
                fakeEndpoint: "https://translation-claude.example.invalid/v1",
                hint: "测试以假端点与假账户配置运行，凭据由凭据设施注入。"
            )),
            // 扩展 T55-13：自定义翻译端点（用户自备端点与账户）。
            makeEntry(draft: EntryDraft(
                displayName: "自定义翻译端点",
                providerRaw: "mactool.provider.translation.custom",
                contract: TranslationServiceContract.self,
                isLocalFirst: false,
                capabilities: ["network.egress", "translation.translate"],
                phase: .extensionBatch, taskID: "T55-13",
                fixtureName: "fixture-translation-custom",
                fakeEndpoint: "https://translation-custom.example.invalid/v1",
                hint: "用户自备端点与账户；平台测试以假端点替代真实端点。"
            ))
        ]
    }

    /// 冻结名单扩展条目上传组（T55-14..T55-17，任务编号序）。
    private static func makeUploadExtensionEntries() -> [ProviderCatalogEntry] {
        return [
            // 扩展 T55-14：阿里云 OSS 上传。
            makeEntry(draft: EntryDraft(
                displayName: "阿里云 OSS 上传",
                providerRaw: "mactool.provider.upload.aliyun-oss",
                contract: UploadServiceContract.self,
                isLocalFirst: false,
                capabilities: ["network.egress", "storage.write"],
                phase: .extensionBatch, taskID: "T55-14",
                fixtureName: "fixture-upload-aliyun-oss",
                fakeEndpoint: "https://aliyun-oss.example.invalid/bucket-mactool-test",
                hint: "测试账户经凭据设施注入假配置值，请求只携带账户引用。"
            )),
            // 扩展 T55-15：腾讯云 COS 上传。
            makeEntry(draft: EntryDraft(
                displayName: "腾讯云 COS 上传",
                providerRaw: "mactool.provider.upload.tencent-cos",
                contract: UploadServiceContract.self,
                isLocalFirst: false,
                capabilities: ["network.egress", "storage.write"],
                phase: .extensionBatch, taskID: "T55-15",
                fixtureName: "fixture-upload-tencent-cos",
                fakeEndpoint: "https://tencent-cos.example.invalid/bucket-mactool-test",
                hint: "测试账户经凭据设施注入假配置值，请求只携带账户引用。"
            )),
            // 扩展 T55-16：七牛 Kodo 上传。
            makeEntry(draft: EntryDraft(
                displayName: "七牛 Kodo 上传",
                providerRaw: "mactool.provider.upload.qiniu-kodo",
                contract: UploadServiceContract.self,
                isLocalFirst: false,
                capabilities: ["network.egress", "storage.write"],
                phase: .extensionBatch, taskID: "T55-16",
                fixtureName: "fixture-upload-qiniu-kodo",
                fakeEndpoint: "https://qiniu-kodo.example.invalid/bucket-mactool-test",
                hint: "测试账户经凭据设施注入假配置值，请求只携带账户引用。"
            )),
            // 扩展 T55-17：Cloudflare R2 上传（S3 兼容）。
            makeEntry(draft: EntryDraft(
                displayName: "Cloudflare R2 上传",
                providerRaw: "mactool.provider.upload.cloudflare-r2",
                contract: UploadServiceContract.self,
                isLocalFirst: false,
                capabilities: ["network.egress", "storage.write"],
                phase: .extensionBatch, taskID: "T55-17",
                fixtureName: "fixture-upload-cloudflare-r2",
                fakeEndpoint: "https://cloudflare-r2.example.invalid/bucket-mactool-test",
                hint: "测试账户经凭据设施注入假配置值，请求只携带账户引用。"
            ))
        ]
    }

    /// 冻结名单条目草稿：字段与目录条目字面量一一对应，十参数收拢于此，
    /// 避免构造辅助签名膨胀；调用点保持逐字可读。
    private struct EntryDraft {
        let displayName: String
        let providerRaw: String
        let contract: any FrozenContractMarker.Type
        let isLocalFirst: Bool
        let capabilities: [String]
        let phase: ProviderDeliveryPhase
        let taskID: String
        let fixtureName: String
        let fakeEndpoint: String
        let hint: String
    }

    /// 冻结名单构造辅助：版本范围统一钉在冻结主版本内
    /// （`>=1.0.0 <2.0.0`），能力 ID 经命名空间校验。
    private static func makeEntry(draft: EntryDraft) -> ProviderCatalogEntry {
        try! ProviderCatalogEntry(
            displayName: draft.displayName,
            providerID: try! ProviderID(draft.providerRaw),
            contractID: draft.contract.contractID,
            contractVersion: draft.contract.contractVersion,
            supportedVersionRange: try! VersionRange(parsing: ">=1.0.0 <2.0.0"),
            isLocalFirst: draft.isLocalFirst,
            declaredCapabilities: draft.capabilities.map { try! CapabilityID($0) },
            deliveryPhase: draft.phase,
            deliveryTaskID: draft.taskID,
            testAccountFixtureGuide: try! TestAccountFixtureGuide(
                fixtureName: draft.fixtureName,
                fakeEndpoint: draft.fakeEndpoint,
                configurationHint: draft.hint
            )
        )
    }
}

/// 冻结契约标记协议：供名单构造以类型安全方式引用三契约常量
/// （ServiceContracts 内部，不对外承诺新的抽象层级）。
protocol FrozenContractMarker {
    static var contractID: ServiceContractID { get }
    static var contractVersion: SemanticVersion { get }
}

extension OCRServiceContract: FrozenContractMarker {}
extension TranslationServiceContract: FrozenContractMarker {}
extension UploadServiceContract: FrozenContractMarker {}
// swiftlint:enable force_try
