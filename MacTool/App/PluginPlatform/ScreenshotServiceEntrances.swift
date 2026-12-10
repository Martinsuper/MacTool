//
// ScreenshotServiceEntrances.swift
// MacTool App · PluginPlatform 接线（T54）
//
// 截图服务三入口薄封装（编辑器、Finder、图像工具）：三组入口
// 共用同一 `ScreenshotServiceHub` 实例（构造注入共享），本文件
// 只做纯转发——任务创建、取消传播、历史记账与配置门禁全部由
// 枢纽单点承担，各入口行为一致，不在此复制任何业务语义。
// 默认提供方选择由枢纽按目录首批条目（T51/T52/T53）解析；
// 无已注册提供方时枢纽诚实拒绝（dependencyUnavailable）。
//
// 本文件仅装配与转发，不做界面渲染；具体 UI 呈现归后续产品
// 任务消费本文件与结果面板模型（`panelItems()` 同源投影）。
//

import Foundation
import PlatformServices
import PluginSDK

/// 截图编辑器入口：转发至共享枢纽，入口标签 `.editor`。
struct ScreenshotEditorServiceEntrance: Sendable {
    /// 共享枢纽实例（三入口同实例，构造注入）。
    let hub: ScreenshotServiceHub

    /// OCR 识别转发（参数/结果 DTO 原样透传）。
    func recognize(
        _ request: OCRRecognizeRequest, context: any OperationContext
    ) async throws -> OCRRecognizeResponse {
        try await hub.recognize(request, context: context, entrance: .editor)
    }

    /// 翻译转发。
    func translate(
        _ request: TranslationRequest, context: any OperationContext
    ) async throws -> TranslationResponse {
        try await hub.translate(request, context: context, entrance: .editor)
    }

    /// 上传转发（载荷与去重键原样透传，单次发送语义由协调器承担）。
    func upload(
        _ request: UploadRequest,
        payload: Data,
        historyDedupeKey: String,
        context: any OperationContext
    ) async throws -> UploadExecutionResult {
        try await hub.upload(
            request, payload: payload, historyDedupeKey: historyDedupeKey,
            context: context, entrance: .editor)
    }

    /// 统一历史转发（与另两入口同源同口径）。
    func historyEntries(
        for contract: ScreenshotServiceContractKind? = nil
    ) async -> [ScreenshotServiceHistoryEntry] {
        await hub.historyEntries(for: contract)
    }

    /// 结果面板转发（历史同源投影）。
    func panelItems() async -> [ScreenshotServicePanelItem] {
        await hub.panelItems()
    }
}

/// Finder 入口：转发至共享枢纽，入口标签 `.finder`。
struct ScreenshotFinderServiceEntrance: Sendable {
    /// 共享枢纽实例（三入口同实例，构造注入）。
    let hub: ScreenshotServiceHub

    /// OCR 识别转发。
    func recognize(
        _ request: OCRRecognizeRequest, context: any OperationContext
    ) async throws -> OCRRecognizeResponse {
        try await hub.recognize(request, context: context, entrance: .finder)
    }

    /// 翻译转发。
    func translate(
        _ request: TranslationRequest, context: any OperationContext
    ) async throws -> TranslationResponse {
        try await hub.translate(request, context: context, entrance: .finder)
    }

    /// 上传转发。
    func upload(
        _ request: UploadRequest,
        payload: Data,
        historyDedupeKey: String,
        context: any OperationContext
    ) async throws -> UploadExecutionResult {
        try await hub.upload(
            request, payload: payload, historyDedupeKey: historyDedupeKey,
            context: context, entrance: .finder)
    }

    /// 统一历史转发。
    func historyEntries(
        for contract: ScreenshotServiceContractKind? = nil
    ) async -> [ScreenshotServiceHistoryEntry] {
        await hub.historyEntries(for: contract)
    }

    /// 结果面板转发。
    func panelItems() async -> [ScreenshotServicePanelItem] {
        await hub.panelItems()
    }
}

/// 图像工具入口：转发至共享枢纽，入口标签 `.imageTool`。
struct ScreenshotImageToolServiceEntrance: Sendable {
    /// 共享枢纽实例（三入口同实例，构造注入）。
    let hub: ScreenshotServiceHub

    /// OCR 识别转发。
    func recognize(
        _ request: OCRRecognizeRequest, context: any OperationContext
    ) async throws -> OCRRecognizeResponse {
        try await hub.recognize(request, context: context, entrance: .imageTool)
    }

    /// 翻译转发。
    func translate(
        _ request: TranslationRequest, context: any OperationContext
    ) async throws -> TranslationResponse {
        try await hub.translate(request, context: context, entrance: .imageTool)
    }

    /// 上传转发。
    func upload(
        _ request: UploadRequest,
        payload: Data,
        historyDedupeKey: String,
        context: any OperationContext
    ) async throws -> UploadExecutionResult {
        try await hub.upload(
            request, payload: payload, historyDedupeKey: historyDedupeKey,
            context: context, entrance: .imageTool)
    }

    /// 统一历史转发。
    func historyEntries(
        for contract: ScreenshotServiceContractKind? = nil
    ) async -> [ScreenshotServiceHistoryEntry] {
        await hub.historyEntries(for: contract)
    }

    /// 结果面板转发。
    func panelItems() async -> [ScreenshotServicePanelItem] {
        await hub.panelItems()
    }
}

/// 三入口装配面：持有同一枢纽实例之上的三个薄封装；
/// 另提供组装工厂——建枢纽、按注入处理器注册、返回三入口。
struct ScreenshotServiceEntrances: Sendable {
    /// 截图编辑器入口。
    let editor: ScreenshotEditorServiceEntrance
    /// Finder 入口。
    let finder: ScreenshotFinderServiceEntrance
    /// 图像工具入口。
    let imageTool: ScreenshotImageToolServiceEntrance

    /// 以共享枢纽实例构造三入口（三入口同实例不变量在此收口）。
    init(hub: ScreenshotServiceHub) {
        editor = ScreenshotEditorServiceEntrance(hub: hub)
        finder = ScreenshotFinderServiceEntrance(hub: hub)
        imageTool = ScreenshotImageToolServiceEntrance(hub: hub)
    }

    /// 组装工厂：以目录首批口径建枢纽并注册注入的处理器
    /// （任一契约传 nil 表示该契约本波次不注册，调用时枢纽
    /// 诚实拒绝）；配置缝隙必注入，缺失由枢纽门禁拒绝零调用。
    static func assemble(
        ocr: (providerID: ProviderID, handler: any ScreenshotOCRHandler)? = nil,
        translation: (providerID: ProviderID, handler: any ScreenshotTranslationHandler)? = nil,
        upload: (providerID: ProviderID, handler: any ScreenshotUploadHandler)? = nil,
        configurations: any ScreenshotServiceProviderConfigSeam,
        historyLimit: Int = ScreenshotServiceHub.defaultHistoryLimit,
        panelLimit: Int = ScreenshotServiceHub.defaultPanelLimit,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) async throws -> ScreenshotServiceEntrances {
        let hub = ScreenshotServiceHub(
            configurations: configurations,
            historyLimit: historyLimit,
            panelLimit: panelLimit,
            clock: clock)
        if let ocr {
            try await hub.registerOCR(providerID: ocr.providerID, handler: ocr.handler)
        }
        if let translation {
            try await hub.registerTranslation(
                providerID: translation.providerID, handler: translation.handler)
        }
        if let upload {
            try await hub.registerUpload(
                providerID: upload.providerID, handler: upload.handler)
        }
        return ScreenshotServiceEntrances(hub: hub)
    }
}
