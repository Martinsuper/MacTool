//
// ProviderDirectoryDefinitions.swift
// MacTool 插件平台 · PlatformServices 模块 · Providers/Directory（T55）
//
// 扩展 Provider 数据驱动目录（冻结目录 20 条中补齐其余 17 条：
// OCR 7、翻译 6、上传 4；首批 3 条不重复定义）：
// - 单一事实源是冻结目录 `FrozenServiceProviderList.frozen`：每条定义
//   的提供方 ID、契约、本地优先标志、交付任务编号与缺省端点一律自
//   目录条目逐字复制（见三族定义文件的构造辅助），定义文件只补充
//   认证样式、HTTP 方法、路径后缀与请求/响应映射标识；
// - 目录构建时全量校验：扩展批次 17 条逐条有定义（缺映射构建失败，
//   不在运行时假成功）、无重复、首批条目不被重复定义、契约/本地
//   优先/端点/任务编号与目录条目一致、认证样式配置完整；定义表按
//   ProviderID 原文确定性排序后可迭代；
// - 端点来源：缺省为目录假端点（`.invalid` / localhost 占位），配置
//   可覆盖为账户端点，但远程执行前必须过 `NetworkDestinationPolicy`
//   （https / 环回 http、主机名单精确匹配），见远程执行引擎文件；
// - 诚实边界：各家真实请求/响应字段形态以公开惯例最小集冻结在本波
//   次映射代码注释中；厂商签名差异（OSS/COS 等原生签名）与真实账
//   户联调不在本波次调用面内，认证样式枚举预留替换点；本地 Ollama
//   类提供方以环回端点、无认证样式定义。
//
// 模块边界：本文件只允许 import PluginSDK 与 Foundation。
//
// swiftlint:disable force_try
// 理由：目录定义条目均为自冻结目录逐字复制的字面量，构建校验覆盖构造结果。

import Foundation
import PluginSDK

// MARK: - 族与认证样式

/// 扩展提供方所属服务族（与冻结三契约一一对应）。
public enum ProviderDirectoryFamily: String, Sendable, Hashable, Codable, CaseIterable {
    case ocr
    case translation
    case upload

    /// 对应的冻结契约 ID（单一事实源取自各契约常量）。
    public var contractID: ServiceContractID {
        switch self {
        case .ocr: return OCRServiceContract.contractID
        case .translation: return TranslationServiceContract.contractID
        case .upload: return UploadServiceContract.contractID
        }
    }
}

/// 远程认证样式：定义表以此枚举预留厂商签名替换点。
public enum ProviderDirectoryAuthStyle: String, Sendable, Hashable, Codable, CaseIterable {
    /// 头密钥：秘密原文进入定义指定的请求头（头名见 `authHeaderName`）。
    case headerAPIKey = "header_api_key"
    /// 查询令牌：秘密进入定义指定的 URL 查询项（查询名见 `authQueryName`）。
    case queryToken = "query_token"
    /// Bearer：`Authorization: Bearer <秘密>`。
    case bearer
    /// 无认证本地：仅环回端点，不取用凭据（本地优先标志必须为真）。
    case noneLocal = "none_local"
    /// SigV4 族：秘密只在凭据受限闭包内派生签名后进入 Authorization 头；
    /// OSS/COS/七牛等原生签名差异不在本波次，由此样式预留替换点。
    case signatureV4Family = "signature_v4_family"
}

// MARK: - 定义

/// 一条扩展提供方定义：目录事实字段与映射策略字段的合集。
/// 构造本身不校验；完整性由 `ProviderDirectory.build` 构建时校验。
public struct ProviderDirectoryDefinition: Sendable, Hashable {
    /// 提供方 ID（与目录条目逐字一致）。
    public let providerID: ProviderID
    /// 所属族。
    public let family: ProviderDirectoryFamily
    /// 所属冻结契约 ID（与族、与目录条目三方一致）。
    public let contractID: ServiceContractID
    /// 交付任务编号（T55-NN，自目录条目复制）。
    public let deliveryTaskID: String
    /// 是否本地优先（与目录条目一致）。
    public let isLocalFirst: Bool
    /// 缺省端点：目录假端点占位原文；配置覆盖值在执行引擎解析。
    public let defaultEndpoint: String
    /// 认证样式。
    public let authStyle: ProviderDirectoryAuthStyle
    /// 头密钥 / Bearer / SigV4 族的请求头名；其余样式为 nil。
    public let authHeaderName: String?
    /// 查询令牌的查询项名；其余样式为 nil。
    public let authQueryName: String?
    /// HTTP 方法（OCR/翻译为 POST，上传为 PUT）。
    public let httpMethod: String
    /// 追加到端点基址之后的路径后缀（空串表示基址即完整路径，如 Ollama）。
    public let endpointPathSuffix: String
    /// 请求映射策略标识（族内映射函数的冻结分派键）。
    public let requestMappingID: String
    /// 响应映射策略标识（族内映射函数的冻结分派键）。
    public let responseMappingID: String
    /// 响应中行数组的键名（仅 OCR 使用，其余族为空串）。
    public let responseLinesKey: String
    /// 响应中文本/对象标识的键名（族内最小形态的冻结键）。
    public let responseTextKey: String

    public init(
        providerID: ProviderID,
        family: ProviderDirectoryFamily,
        contractID: ServiceContractID,
        deliveryTaskID: String,
        isLocalFirst: Bool,
        defaultEndpoint: String,
        authStyle: ProviderDirectoryAuthStyle,
        authHeaderName: String?,
        authQueryName: String?,
        httpMethod: String,
        endpointPathSuffix: String,
        requestMappingID: String,
        responseMappingID: String,
        responseLinesKey: String,
        responseTextKey: String
    ) {
        self.providerID = providerID
        self.family = family
        self.contractID = contractID
        self.deliveryTaskID = deliveryTaskID
        self.isLocalFirst = isLocalFirst
        self.defaultEndpoint = defaultEndpoint
        self.authStyle = authStyle
        self.authHeaderName = authHeaderName
        self.authQueryName = authQueryName
        self.httpMethod = httpMethod
        self.endpointPathSuffix = endpointPathSuffix
        self.requestMappingID = requestMappingID
        self.responseMappingID = responseMappingID
        self.responseLinesKey = responseLinesKey
        self.responseTextKey = responseTextKey
    }
}

// MARK: - 构建错误

/// 目录构建错误：全部携带确定性令牌（ProviderID 原文或任务编号），
/// 不含端点查询、头值或任何凭据材料。
public enum ProviderDirectoryError: Error, Equatable, Sendable {
    /// 冻结目录中查不到定义声明的提供方（携带 ProviderID 原文）。
    case missingCatalogEntry(String)
    /// 扩展批次条目缺少定义（携带 ProviderID 原文）：构建失败，
    /// 绝不在运行时以假成功代替缺失映射。
    case missingDefinition(String)
    /// 同一 ProviderID 被定义多次（携带 ProviderID 原文）。
    case duplicateDefinition(String)
    /// 定义指向首批条目（携带 ProviderID 原文）：首批已实现，不重复定义。
    case firstBatchDefinitionDuplicated(String)
    /// 定义不在冻结目录内（携带 ProviderID 原文）。
    case unexpectedDefinition(String)
    /// 定义契约与目录条目或族不一致（携带 ProviderID 原文）。
    case contractMismatch(String)
    /// 本地优先标志与目录条目不一致（携带 ProviderID 原文）。
    case localFirstMismatch(String)
    /// 缺省端点与目录假端点不一致（携带 ProviderID 原文）。
    case endpointMismatch(String)
    /// 交付任务编号与目录条目不一致（携带 ProviderID 原文）。
    case deliveryTaskMismatch(String)
    /// 请求/响应映射标识为空（携带 ProviderID 原文）。
    case emptyMappingIdentifier(String)
    /// 认证样式配置不完整（携带 ProviderID 原文与字段令牌）。
    case invalidAuthConfiguration(providerID: String, field: String)
    /// HTTP 方法为空或路径后缀形态非法（携带 ProviderID 原文与字段令牌）。
    case invalidRequestShape(providerID: String, field: String)
}

// MARK: - 目录

/// 扩展提供方目录：排序后的定义表值类型。
/// 构建经 `build(definitions:catalog:)` 全量校验；查找按 ProviderID。
public struct ProviderDirectory: Sendable, Hashable {
    /// 确定性排序（ProviderID 原文序）的定义表。
    public let definitions: [ProviderDirectoryDefinition]

    init(definitions: [ProviderDirectoryDefinition]) {
        self.definitions = definitions
    }

    /// 定义总数（冻结扩展批次应为 17）。
    public var count: Int { definitions.count }

    /// 全部定义 ProviderID 集合（与目录条目 ID 集合全等的前提）。
    public var providerIDs: Set<ProviderID> { Set(definitions.map(\.providerID)) }

    /// 按 ProviderID 查找定义；缺失返回 nil（构建期已保证扩展批次全覆盖）。
    public func definition(providerID: ProviderID) -> ProviderDirectoryDefinition? {
        definitions.first { $0.providerID == providerID }
    }

    /// 某族定义（保持排序后顺序）。
    public func definitions(for family: ProviderDirectoryFamily) -> [ProviderDirectoryDefinition] {
        definitions.filter { $0.family == family }
    }

    /// 由三族定义表与冻结目录构建并全量校验；任一不一致抛
    /// `ProviderDirectoryError`，不产出部分目录。
    public static func build(
        definitions: [ProviderDirectoryDefinition],
        catalog: FrozenServiceProviderList = .frozen
    ) throws -> ProviderDirectory {
        // 1. 重复定义拒绝（按输入序确定性地报告首个重复项）。
        var seen = Set<ProviderID>()
        for definition in definitions {
            guard seen.insert(definition.providerID).inserted else {
                throw ProviderDirectoryError.duplicateDefinition(definition.providerID.rawValue)
            }
        }
        // 2. 首批条目不得重复定义；目录外条目拒绝。
        let firstBatchIDs = Set(catalog.firstBatchEntries.map(\.providerID))
        for definition in definitions {
            if firstBatchIDs.contains(definition.providerID) {
                throw ProviderDirectoryError.firstBatchDefinitionDuplicated(
                    definition.providerID.rawValue)
            }
            guard catalog.entry(providerID: definition.providerID) != nil else {
                throw ProviderDirectoryError.unexpectedDefinition(definition.providerID.rawValue)
            }
        }
        // 3. 扩展批次逐条必须有定义（缺映射构建失败）。
        for entry in catalog.extensionEntries {
            guard definitions.contains(where: { $0.providerID == entry.providerID }) else {
                throw ProviderDirectoryError.missingDefinition(entry.providerID.rawValue)
            }
        }
        // 4. 逐条与目录条目核对复制字段与认证/映射配置。
        for definition in definitions {
            let entry = catalog.entry(providerID: definition.providerID)! // 已由步骤 2 保证存在
            try validate(definition: definition, entry: entry)
        }
        // 5. 确定性排序后产出。
        let sorted = definitions.sorted { $0.providerID.rawValue < $1.providerID.rawValue }
        return ProviderDirectory(definitions: sorted)
    }

    /// 单条定义与目录条目字段核对（构建步骤 4）：契约、本地优先、端点、
    /// 任务编号、映射标识与请求形状，任一不一致抛结构化错误。
    private static func validate(
        definition: ProviderDirectoryDefinition, entry: ProviderCatalogEntry
    ) throws {
        guard definition.contractID == entry.contractID,
            definition.family.contractID == entry.contractID
        else {
            throw ProviderDirectoryError.contractMismatch(definition.providerID.rawValue)
        }
        guard definition.isLocalFirst == entry.isLocalFirst else {
            throw ProviderDirectoryError.localFirstMismatch(definition.providerID.rawValue)
        }
        guard definition.defaultEndpoint == entry.testAccountFixtureGuide.fakeEndpoint else {
            throw ProviderDirectoryError.endpointMismatch(definition.providerID.rawValue)
        }
        guard definition.deliveryTaskID == entry.deliveryTaskID else {
            throw ProviderDirectoryError.deliveryTaskMismatch(definition.providerID.rawValue)
        }
        guard !definition.requestMappingID.isEmpty,
            !definition.responseMappingID.isEmpty
        else {
            throw ProviderDirectoryError.emptyMappingIdentifier(definition.providerID.rawValue)
        }
        guard !definition.httpMethod.isEmpty else {
            throw ProviderDirectoryError.invalidRequestShape(
                providerID: definition.providerID.rawValue, field: "httpMethod")
        }
        guard definition.endpointPathSuffix.isEmpty
            || definition.endpointPathSuffix.hasPrefix("/")
        else {
            throw ProviderDirectoryError.invalidRequestShape(
                providerID: definition.providerID.rawValue, field: "endpointPathSuffix")
        }
        try validateAuthStyle(definition)
    }

    /// 认证样式配置校验（构建步骤 4 的认证分支）：按样式枚举核对头/查询
    /// 配置完备性与本地样式的 localFirst 约束。
    private static func validateAuthStyle(_ definition: ProviderDirectoryDefinition) throws {
        switch definition.authStyle {
        case .headerAPIKey:
            guard definition.authHeaderName != nil, !definition.authHeaderName!.isEmpty,
                definition.authQueryName == nil
            else {
                throw ProviderDirectoryError.invalidAuthConfiguration(
                    providerID: definition.providerID.rawValue, field: "authHeaderName")
            }
        case .bearer, .signatureV4Family:
            guard definition.authHeaderName == "Authorization",
                definition.authQueryName == nil
            else {
                throw ProviderDirectoryError.invalidAuthConfiguration(
                    providerID: definition.providerID.rawValue, field: "authHeaderName")
            }
        case .queryToken:
            guard definition.authQueryName != nil, !definition.authQueryName!.isEmpty,
                definition.authHeaderName == nil
            else {
                throw ProviderDirectoryError.invalidAuthConfiguration(
                    providerID: definition.providerID.rawValue, field: "authQueryName")
            }
        case .noneLocal:
            guard definition.authHeaderName == nil, definition.authQueryName == nil,
                definition.isLocalFirst
            else {
                throw ProviderDirectoryError.invalidAuthConfiguration(
                    providerID: definition.providerID.rawValue, field: "noneLocal")
            }
        }
    }

    /// 冻结扩展目录：三族定义表（OCR 7 + 翻译 6 + 上传 4）经构建校验。
    /// 常量字面量均已核对；构建失败只可能源于本表与冻结目录漂移，
    /// 属装配错误，沿用模块内常量先例以 `try!` 在首次访问时暴露。
    public static let frozenExtension: ProviderDirectory = try! build(
        definitions:
            ProviderDirectoryOCRDefinitions.definitions
                + ProviderDirectoryTranslationDefinitions.definitions
                + ProviderDirectoryUploadDefinitions.definitions
    )
}

// swiftlint:enable force_try
