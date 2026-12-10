//
// ScreenshotServiceHubTypes.swift
// MacTool 插件平台 · PlatformServices 模块 · Providers/Shared（T54）
//
// 截图服务共享枢纽的类型面（docs/plugin-implementation-tasks.md T54）：
// - 三契约类别、三个截图入口、提供方配置缝隙与静态配置实现；
// - 三契约处理器缝隙：签名与 T51/T52/T53 公开入口对齐
//   （OCR/翻译为 `invoke(_:context:)`，上传对齐协调器
//   `execute(request:payload:historyDedupeKey:)` 并补操作上下文）；
// - Provider 适配器：把既有公开面原样包装为处理器缝隙，不改写参数；
// - 历史条目与结果面板条目：面板条目由历史条目投影派生（同一批
//   记录来源），摘要只含计数与标识，不含正文或凭据。
//
// 模块边界：本文件只允许 import PluginSDK 与 Foundation；不得
// 导入 PluginKernel（共享枢纽住 PlatformServices，装配经宿主层）。
//

import Foundation
import PluginSDK

// MARK: - 契约类别与入口类别

/// 截图服务契约类别：枢纽注册表与选择策略的键。
public enum ScreenshotServiceContractKind: String, Sendable, Hashable, CaseIterable {
    /// OCR 识别（冻结契约 `mactool.service.ocr`，方法 `recognize`）。
    case ocr
    /// 翻译（冻结契约 `mactool.service.translation`，方法 `translate`）。
    case translation
    /// 上传（冻结契约 `mactool.service.upload`，方法 `upload-object`）。
    case upload

    /// 对应的冻结契约 ID（单一事实源取自各契约常量）。
    public var contractID: ServiceContractID {
        switch self {
        case .ocr: return OCRServiceContract.contractID
        case .translation: return TranslationServiceContract.contractID
        case .upload: return UploadServiceContract.contractID
        }
    }

    /// 对应的冻结方法 ID。
    public var methodID: MethodID {
        switch self {
        case .ocr: return OCRServiceContract.methodID
        case .translation: return TranslationServiceContract.methodID
        case .upload: return UploadServiceContract.methodID
        }
    }
}

/// 截图服务入口类别：三个入口共用同一枢纽实例，仅入口标签不同。
public enum ScreenshotServiceEntranceKind: String, Sendable, Hashable, CaseIterable {
    /// 截图编辑器入口。
    case editor
    /// Finder 入口。
    case finder
    /// 图像工具入口。
    case imageTool
}

// MARK: - 提供方配置缝隙

/// 提供方配置值：字段口径以各契约既有字段为准，只作调用门禁与
/// 一致性核验，绝不回写改写请求 DTO。秘密本身永不进入本类型
/// （账户只携带配置引用，与上传请求 `accountRef` 同口径）。
public struct ScreenshotProviderConfiguration: Sendable, Equatable {
    /// 账户配置引用（上传契约 `UploadRequest.accountRef`）；非上传
    /// 契约可为 nil，表示该提供方无账户配置要求。
    public let accountReference: String?
    /// 期望识别语言（OCR 请求 `preferredLanguages` 口径）；仅供
    /// 配置完整性表达，枢纽不据此改写请求。
    public let preferredLanguages: [String]
    /// 目标语言（翻译请求 `targetLanguage` 口径）；仅供配置完整性
    /// 表达，枢纽不据此改写请求。
    public let targetLanguage: String?

    /// 公开构造；全部字段可缺省。
    public init(
        accountReference: String? = nil,
        preferredLanguages: [String] = [],
        targetLanguage: String? = nil
    ) {
        self.accountReference = accountReference
        self.preferredLanguages = preferredLanguages
        self.targetLanguage = targetLanguage
    }
}

/// 提供方配置缝隙：按（提供方, 契约）读取配置；返回 nil 表示
/// 配置缺失，枢纽据此结构化拒绝且不触达提供方处理器。
public protocol ScreenshotServiceProviderConfigSeam: Sendable {
    /// 读取指定提供方在指定契约下的配置；缺失返回 nil。
    func configuration(
        providerID: ProviderID, contract: ScreenshotServiceContractKind
    ) async throws -> ScreenshotProviderConfiguration?
}

/// 静态配置缝隙：以字典保存（提供方 → 配置），未登记即缺失。
/// 供宿主装配与测试注入；生产账户配置由宿主层桥接后注入实现。
/// 公开类型名已冻结且直述静态提供方配置集合语义，改名将破坏装配与测试引用。
public struct StaticScreenshotServiceProviderConfigurations: // swiftlint:disable:this type_name
    ScreenshotServiceProviderConfigSeam {
    private let configurations: [ProviderID: ScreenshotProviderConfiguration]

    /// 按提供方字典构造。
    public init(_ configurations: [ProviderID: ScreenshotProviderConfiguration]) {
        self.configurations = configurations
    }

    /// 便捷构造：为一组提供方登记同一份配置值。
    public init(
        configuring providerIDs: [ProviderID],
        with configuration: ScreenshotProviderConfiguration
    ) {
        var table: [ProviderID: ScreenshotProviderConfiguration] = [:]
        for providerID in providerIDs { table[providerID] = configuration }
        self.configurations = table
    }

    public func configuration(
        providerID: ProviderID, contract: ScreenshotServiceContractKind
    ) async throws -> ScreenshotProviderConfiguration? {
        configurations[providerID]
    }
}

// MARK: - 处理器缝隙

/// OCR 处理器缝隙：签名与 T51 Provider 公开入口
/// `invoke(_:context:)` 对齐（输入/输出均为冻结契约 DTO）。
public protocol ScreenshotOCRHandler: Sendable {
    /// 执行一次识别；参数与结果 DTO 原样透传。
    func invoke(
        _ input: OCRRecognizeRequest, context: any OperationContext
    ) async throws -> OCRRecognizeResponse
}

/// 翻译处理器缝隙：签名与 T52 Provider 公开入口对齐。
public protocol ScreenshotTranslationHandler: Sendable {
    /// 执行一次翻译；参数与结果 DTO 原样透传。
    func invoke(
        _ input: TranslationRequest, context: any OperationContext
    ) async throws -> TranslationResponse
}

/// 上传处理器缝隙：对齐 T53 协调器
/// `execute(request:payload:historyDedupeKey:)`，另补操作上下文
/// 以便与另两契约统一取消与门禁语义。载荷字节随调用透传，
/// 不经资源句柄二次读取。
public protocol ScreenshotUploadHandler: Sendable {
    /// 执行一次上传（协调器单次发送语义由实现承担，枢纽不重试）。
    func upload(
        _ request: UploadRequest,
        payload: Data,
        historyDedupeKey: String,
        context: any OperationContext
    ) async throws -> UploadExecutionResult
}

// MARK: - Provider 适配器（既有公开面原样包装）

/// OCR Provider 适配器：把任意输入/输出与 OCR 契约对齐的
/// `ServiceProvider`（如 `AppleVisionOCRProvider`）包装为缝隙。
public struct ScreenshotOCRProviderAdapter<Provider: ServiceProvider>:
    ScreenshotOCRHandler
where Provider.Input == OCRRecognizeRequest, Provider.Output == OCRRecognizeResponse {
    /// 被包装的 Provider。
    public let provider: Provider

    /// 公开构造。
    public init(_ provider: Provider) {
        self.provider = provider
    }

    public func invoke(
        _ input: OCRRecognizeRequest, context: any OperationContext
    ) async throws -> OCRRecognizeResponse {
        try await provider.invoke(input, context: context)
    }
}

/// 翻译 Provider 适配器：把任意输入/输出与翻译契约对齐的
/// `ServiceProvider`（如 `AppleTranslationProvider`）包装为缝隙。
public struct ScreenshotTranslationProviderAdapter<Provider: ServiceProvider>:
    ScreenshotTranslationHandler
where Provider.Input == TranslationRequest, Provider.Output == TranslationResponse {
    /// 被包装的 Provider。
    public let provider: Provider

    /// 公开构造。
    public init(_ provider: Provider) {
        self.provider = provider
    }

    public func invoke(
        _ input: TranslationRequest, context: any OperationContext
    ) async throws -> TranslationResponse {
        try await provider.invoke(input, context: context)
    }
}

/// 上传协调器适配器：把 T53 `UploadCoordinator` 包装为缝隙
/// （协调器的查询项取空集，与其公开默认口径一致）。
public struct ScreenshotUploadCoordinatorAdapter: ScreenshotUploadHandler {
    /// 被包装的上传协调器（T53 统一历史所有者与单次发送语义）。
    public let coordinator: UploadCoordinator

    /// 公开构造。
    public init(_ coordinator: UploadCoordinator) {
        self.coordinator = coordinator
    }

    public func upload(
        _ request: UploadRequest,
        payload: Data,
        historyDedupeKey: String,
        context: any OperationContext
    ) async throws -> UploadExecutionResult {
        try await coordinator.execute(
            request: request, payload: payload, historyDedupeKey: historyDedupeKey)
    }
}

// MARK: - 历史与面板条目

/// 统一历史条目：仅成功调用写入（OCR 识别完成、翻译 completed、
/// 上传 committed）。时间戳来自注入时钟；摘要只含计数与对象标识，
/// 不含识别/译文正文与任何凭据；去重键仅上传契约携带。
public struct ScreenshotServiceHistoryEntry: Sendable, Equatable {
    /// 单调递增序号（枢纽内分配，淘汰后不复用）。
    public let sequence: Int64
    /// 完成时刻（注入时钟）。
    public let timestamp: Date
    /// 发起入口类别。
    public let entrance: ScreenshotServiceEntranceKind
    /// 契约类别。
    public let contractKind: ScreenshotServiceContractKind
    /// 冻结契约 ID。
    public let contractID: ServiceContractID
    /// 实际执行的提供方。
    public let providerID: ProviderID
    /// 上传去重键（成功响应 `historyHint.dedupeKey`）；其余契约 nil。
    public let dedupeKey: String?
    /// 脱敏摘要：只含计数、状态与对象标识，不含正文/凭据。
    public let summary: String
    /// 结果面板状态描述（`recognized` / `completed` / `committed`）。
    public let outcomeDescription: String
    /// 本次调用耗时毫秒（注入时钟差值）。
    public let durationMilliseconds: Int64

    /// 公开构造（枢纽记账与测试夹具共用）。
    public init(
        sequence: Int64,
        timestamp: Date,
        entrance: ScreenshotServiceEntranceKind,
        contractKind: ScreenshotServiceContractKind,
        contractID: ServiceContractID,
        providerID: ProviderID,
        dedupeKey: String?,
        summary: String,
        outcomeDescription: String,
        durationMilliseconds: Int64
    ) {
        self.sequence = sequence
        self.timestamp = timestamp
        self.entrance = entrance
        self.contractKind = contractKind
        self.contractID = contractID
        self.providerID = providerID
        self.dedupeKey = dedupeKey
        self.summary = summary
        self.outcomeDescription = outcomeDescription
        self.durationMilliseconds = durationMilliseconds
    }
}

/// 结果面板条目：纯值视图模型，直接由历史条目投影派生，
/// 面板与历史共享同一批记录来源（不另存副本数据）。
public struct ScreenshotServicePanelItem: Sendable, Equatable {
    /// 对应历史条目序号。
    public let sequence: Int64
    /// 完成时刻（注入时钟）。
    public let timestamp: Date
    /// 发起入口类别。
    public let entrance: ScreenshotServiceEntranceKind
    /// 类别（契约类别）。
    public let category: ScreenshotServiceContractKind
    /// 执行提供方。
    public let providerID: ProviderID
    /// 状态描述（与历史条目 `outcomeDescription` 同源）。
    public let statusDescription: String
    /// 脱敏摘要（与历史条目同源）。
    public let summary: String
    /// 本次调用耗时毫秒。
    public let durationMilliseconds: Int64

    /// 由历史条目投影构造：字段逐项同源，不持有第二份记录。
    public init(entry: ScreenshotServiceHistoryEntry) {
        sequence = entry.sequence
        timestamp = entry.timestamp
        entrance = entry.entrance
        category = entry.contractKind
        providerID = entry.providerID
        statusDescription = entry.outcomeDescription
        summary = entry.summary
        durationMilliseconds = entry.durationMilliseconds
    }
}
