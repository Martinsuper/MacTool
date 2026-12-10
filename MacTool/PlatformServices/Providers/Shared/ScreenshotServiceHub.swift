//
// ScreenshotServiceHub.swift
// MacTool 插件平台 · PlatformServices 模块 · Providers/Shared（T54）
//
// 截图服务共享枢纽（actor 串行，docs/plugin-implementation-tasks.md
// T54、docs/plugin-architecture.md Provider 注册/选择口径）：
// - 注册表：按（契约 → 候选提供方集合）注册三契约处理器；同一
//   提供方重复注册（含跨契约重复占用）结构化拒绝；未注册契约
//   调用结构化拒绝，绝不静默改用其他契约或提供方；
// - 提供方选择：每契约维护当前激活提供方，初始为目录首批条目
//   （T51/T52/T53）对应已注册者；显式切换仅影响其后发起的调用，
//   在途调用以发起时快照（提供方 + 处理器）完成，不打断、不串话；
// - 统一调用面：OCR/翻译/上传经枢纽转发，DTO 原样透传不改写；
//   调用方取消协作传播到处理器且结果不入历史；处理器
//   `PluginError` 原样上抛，其余错误归一为结构化业务失败；
// - 统一历史：仅成功调用记入有界历史——注入时钟时间戳、提供方、
//   契约、去重键（上传）、脱敏摘要与耗时；失败/取消/翻译未完成/
//   上传结果未知不入历史；上限按插入序确定性淘汰最旧条目；
// - 结果面板：条目由历史同源投影（`panelItems()`），无副本存储；
// - 配置门禁：调用前经注入缝隙读取提供方配置，缺失结构化拒绝
//   且零触达处理器；上传账户引用与配置不一致同样零触达拒绝。
//
// 并发注意：actor 方法在首个挂起点（配置读取/处理器调用）之前
// 同步完成快照，挂起期间切换提供方不影响已快照的在途调用；
// 历史记账在调用返回后重新进入 actor 串行区执行。
//
// 模块边界：只允许 import PluginSDK 与 Foundation（PluginSDK
// 已 @_exported 契约与核心类型）；不得导入 PluginKernel。
//

import Foundation
import PluginSDK

/// 截图服务共享枢纽：注册、选择、转发、统一历史与结果面板单点。
public actor ScreenshotServiceHub {
    /// 默认历史上限（条目数）；更小值经构造注入，至少钳制为 1。
    public static let defaultHistoryLimit = 200
    /// 默认面板条目上限（历史窗口内最近条目数）；至少钳制为 1。
    public static let defaultPanelLimit = 50

    /// 一次调用发起时的快照：提供方、入口与开始时刻（注入时钟）。
    private struct CallSnapshot {
        let providerID: ProviderID
        let entrance: ScreenshotServiceEntranceKind
        let startedAt: Date
    }

    private let catalogEntries: [ProviderCatalogEntry]
    private let configurations: any ScreenshotServiceProviderConfigSeam
    private let historyLimit: Int
    private let panelLimit: Int
    private let clock: @Sendable () -> Date

    private var ocrHandlers: [ProviderID: any ScreenshotOCRHandler] = [:]
    private var translationHandlers: [ProviderID: any ScreenshotTranslationHandler] = [:]
    private var uploadHandlers: [ProviderID: any ScreenshotUploadHandler] = [:]
    /// 每契约显式选择（未设置时按目录首批条目顺序解析默认值）。
    private var explicitSelection: [ScreenshotServiceContractKind: ProviderID] = [:]

    private var entries: [ScreenshotServiceHistoryEntry] = []
    private var nextSequence: Int64 = 1
    private var inFlight: Int = 0

    /// 公开构造：目录条目默认取冻结首批（T51/T52/T53）；
    /// 配置缝隙必注入；时钟注入（测试以手动推进时钟替换）。
    public init(
        catalogEntries: [ProviderCatalogEntry] = FrozenServiceProviderList.frozen.firstBatchEntries,
        configurations: any ScreenshotServiceProviderConfigSeam,
        historyLimit: Int = ScreenshotServiceHub.defaultHistoryLimit,
        panelLimit: Int = ScreenshotServiceHub.defaultPanelLimit,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.catalogEntries = catalogEntries
        self.configurations = configurations
        self.historyLimit = max(1, historyLimit)
        self.panelLimit = max(1, panelLimit)
        self.clock = clock
    }

    // MARK: - 注册表

    /// 注册 OCR 处理器；重复注册同一提供方结构化拒绝。
    public func registerOCR(
        providerID: ProviderID, handler: any ScreenshotOCRHandler
    ) throws {
        try register(providerID: providerID, contract: .ocr, handler: handler) {
            self.ocrHandlers[$0] = $1
        }
    }

    /// 注册翻译处理器；重复注册同一提供方结构化拒绝。
    public func registerTranslation(
        providerID: ProviderID, handler: any ScreenshotTranslationHandler
    ) throws {
        try register(providerID: providerID, contract: .translation, handler: handler) {
            self.translationHandlers[$0] = $1
        }
    }

    /// 注册上传处理器；重复注册同一提供方结构化拒绝。
    public func registerUpload(
        providerID: ProviderID, handler: any ScreenshotUploadHandler
    ) throws {
        try register(providerID: providerID, contract: .upload, handler: handler) {
            self.uploadHandlers[$0] = $1
        }
    }

    /// 注册共用门禁：提供方 ID 在全部契约内唯一（与冻结目录
    /// 一致），重复占用（含跨契约）以 invalidState 拒绝；
    /// 校验通过后经存储闭包按契约写入。
    private func register<Handler>(
        providerID: ProviderID,
        contract: ScreenshotServiceContractKind,
        handler: Handler,
        store: (ProviderID, Handler) -> Void
    ) throws {
        let alreadyRegistered = ocrHandlers[providerID] != nil
            || translationHandlers[providerID] != nil
            || uploadHandlers[providerID] != nil
        guard !alreadyRegistered else {
            throw PluginError.invalidState(
                "提供方重复注册：\(providerID.rawValue)",
                details: .object([
                    "reason": .string("duplicateProvider"),
                    "contractID": .string(contract.contractID.rawValue),
                    "providerID": .string(providerID.rawValue)
                ]))
        }
        store(providerID, handler)
    }

    /// 指定契约下已注册的提供方列表：按目录条目序、未在目录内
    /// 的按注册序在后（均以 rawValue 稳定排序兜底确定性）。
    public func registeredProviderIDs(
        for contract: ScreenshotServiceContractKind
    ) -> [ProviderID] {
        let registered = registeredIDs(for: contract)
        let catalogOrder = catalogEntries.compactMap { entry -> ProviderID? in
            guard entry.contractID == contract.contractID,
                registered.contains(entry.providerID) else { return nil }
            return entry.providerID
        }
        let remainder = registered
            .filter { !catalogOrder.contains($0) }
            .sorted { $0.rawValue < $1.rawValue }
        return catalogOrder + remainder
    }

    // MARK: - 提供方选择

    /// 当前激活提供方：显式选择优先，否则目录首批条目顺序中
    /// 首个已注册者；无已注册者返回 nil（调用时结构化拒绝）。
    public func activeProviderID(
        for contract: ScreenshotServiceContractKind
    ) -> ProviderID? {
        resolveActiveProvider(for: contract)
    }

    /// 切换指定契约的激活提供方：仅影响其后发起的调用；
    /// 未注册提供方结构化拒绝，不改变当前选择。
    public func setActiveProvider(
        _ providerID: ProviderID, for contract: ScreenshotServiceContractKind
    ) throws {
        guard registeredIDs(for: contract).contains(providerID) else {
            throw PluginError.invalidState(
                "提供方未在该契约下注册：\(providerID.rawValue)",
                details: .object([
                    "reason": .string("providerNotRegisteredForContract"),
                    "contractID": .string(contract.contractID.rawValue),
                    "providerID": .string(providerID.rawValue)
                ]))
        }
        explicitSelection[contract] = providerID
    }

    /// 解析激活提供方（actor 同步区，无挂起）。
    private func resolveActiveProvider(
        for contract: ScreenshotServiceContractKind
    ) -> ProviderID? {
        if let explicit = explicitSelection[contract],
            registeredIDs(for: contract).contains(explicit) {
            return explicit
        }
        for entry in catalogEntries where entry.contractID == contract.contractID {
            if registeredIDs(for: contract).contains(entry.providerID) {
                return entry.providerID
            }
        }
        return nil
    }

    private func registeredIDs(
        for contract: ScreenshotServiceContractKind
    ) -> Set<ProviderID> {
        switch contract {
        case .ocr: return Set(ocrHandlers.keys)
        case .translation: return Set(translationHandlers.keys)
        case .upload: return Set(uploadHandlers.keys)
        }
    }

    // MARK: - 统一调用面

    /// OCR 识别：快照提供方 → 配置门禁 → 处理器转发 → 成功记账。
    /// 请求/响应 DTO 原样透传；取消不入历史；失败原样上抛。
    public func recognize(
        _ request: OCRRecognizeRequest,
        context: any OperationContext,
        entrance: ScreenshotServiceEntranceKind = .editor
    ) async throws -> OCRRecognizeResponse {
        let snapshot = try makeSnapshot(for: .ocr, entrance: entrance)
        guard let handler = ocrHandlers[snapshot.providerID] else {
            throw Self.providerMissing(contract: .ocr)
        }
        inFlight += 1
        do {
            try context.checkCancellation()
            _ = try await loadConfiguration(
                providerID: snapshot.providerID, contract: .ocr)
            let response = try await handler.invoke(request, context: context)
            if Task.isCancelled {
                throw PluginError.cancelled(
                    "OCR 调用已取消", operationID: context.identity.operationID)
            }
            recordSuccess(
                snapshot, contract: .ocr, dedupeKey: nil,
                summary: Self.ocrSummary(response), outcomeDescription: "recognized")
            inFlight -= 1
            return response
        } catch let error as PluginError {
            inFlight -= 1
            throw error
        } catch is CancellationError {
            inFlight -= 1
            throw PluginError.cancelled(
                "OCR 调用已取消", operationID: context.identity.operationID)
        } catch {
            inFlight -= 1
            throw PluginError.businessFailure(
                "OCR 调用失败", retry: .safe, operationID: context.identity.operationID)
        }
    }

    /// 翻译：转发口径同 OCR；仅 `completed` 终态记入历史，
    /// `incomplete` 部分译文原样返回但不记为成功。
    public func translate(
        _ request: TranslationRequest,
        context: any OperationContext,
        entrance: ScreenshotServiceEntranceKind = .editor
    ) async throws -> TranslationResponse {
        let snapshot = try makeSnapshot(for: .translation, entrance: entrance)
        guard let handler = translationHandlers[snapshot.providerID] else {
            throw Self.providerMissing(contract: .translation)
        }
        inFlight += 1
        do {
            try context.checkCancellation()
            _ = try await loadConfiguration(
                providerID: snapshot.providerID, contract: .translation)
            let response = try await handler.invoke(request, context: context)
            if Task.isCancelled {
                throw PluginError.cancelled(
                    "翻译调用已取消", operationID: context.identity.operationID)
            }
            if response.completionStatus == .completed {
                recordSuccess(
                    snapshot, contract: .translation, dedupeKey: nil,
                    summary: Self.translationSummary(response),
                    outcomeDescription: "completed")
            }
            inFlight -= 1
            return response
        } catch let error as PluginError {
            inFlight -= 1
            throw error
        } catch is CancellationError {
            inFlight -= 1
            throw PluginError.cancelled(
                "翻译调用已取消", operationID: context.identity.operationID)
        } catch {
            inFlight -= 1
            throw PluginError.businessFailure(
                "翻译调用失败", retry: .safe, operationID: context.identity.operationID)
        }
    }

    /// 上传：转发口径同上，另加账户引用与配置一致性门禁；
    /// 仅 `committed` 终态记入历史（携带响应去重键），结果未知
    /// 原样返回且不入历史、不重试（单次发送由协调器承担）。
    public func upload(
        _ request: UploadRequest,
        payload: Data,
        historyDedupeKey: String,
        context: any OperationContext,
        entrance: ScreenshotServiceEntranceKind = .editor
    ) async throws -> UploadExecutionResult {
        let snapshot = try makeSnapshot(for: .upload, entrance: entrance)
        guard let handler = uploadHandlers[snapshot.providerID] else {
            throw Self.providerMissing(contract: .upload)
        }
        inFlight += 1
        do {
            try context.checkCancellation()
            let configuration = try await loadConfiguration(
                providerID: snapshot.providerID, contract: .upload)
            if let expectedAccount = configuration.accountReference,
                expectedAccount != request.accountRef {
                throw PluginError.permissionDenied(
                    "上传账户引用与提供方配置不匹配",
                    details: .object([
                        "reason": .string("accountReferenceMismatch"),
                        "providerID": .string(snapshot.providerID.rawValue)
                    ]))
            }
            let result = try await handler.upload(
                request, payload: payload, historyDedupeKey: historyDedupeKey,
                context: context)
            if Task.isCancelled {
                throw PluginError.cancelled(
                    "上传调用已取消", operationID: context.identity.operationID)
            }
            if case .succeeded(let success) = result.outcome {
                recordSuccess(
                    snapshot, contract: .upload,
                    dedupeKey: success.historyHint.dedupeKey,
                    summary: Self.uploadSummary(success),
                    outcomeDescription: "committed")
            }
            inFlight -= 1
            return result
        } catch let error as PluginError {
            inFlight -= 1
            throw error
        } catch is CancellationError {
            inFlight -= 1
            throw PluginError.cancelled(
                "上传调用已取消", operationID: context.identity.operationID)
        } catch {
            inFlight -= 1
            throw PluginError.businessFailure(
                "上传调用失败", retry: .never, operationID: context.identity.operationID)
        }
    }

    // MARK: - 历史与面板可观测面

    /// 当前在途调用数（泄漏断言与诊断用）。
    public var currentInFlightCount: Int { inFlight }

    /// 历史条目（插入序）：可按契约筛选。失败/取消从未写入。
    public func historyEntries(
        for contract: ScreenshotServiceContractKind? = nil
    ) -> [ScreenshotServiceHistoryEntry] {
        guard let contract else { return entries }
        return entries.filter { $0.contractKind == contract }
    }

    /// 历史条目计数：可按契约筛选。
    public func historyCount(
        for contract: ScreenshotServiceContractKind? = nil
    ) -> Int {
        guard let contract else { return entries.count }
        return entries.filter { $0.contractKind == contract }.count
    }

    /// 结果面板条目：历史最近 `panelLimit` 条的同源投影，
    /// 不另存副本（面板刷新即重新投影当前历史）。
    public func panelItems() -> [ScreenshotServicePanelItem] {
        entries.suffix(panelLimit).map { ScreenshotServicePanelItem(entry: $0) }
    }

    // MARK: - 内部：快照、门禁、记账与摘要

    /// 发起调用快照：解析激活提供方；无已注册者结构化拒绝
    /// （调用方取消检查在上层方法内随后执行）。
    private func makeSnapshot(
        for contract: ScreenshotServiceContractKind,
        entrance: ScreenshotServiceEntranceKind
    ) throws -> CallSnapshot {
        guard let providerID = resolveActiveProvider(for: contract) else {
            throw Self.unregisteredContract(contract: contract)
        }
        return CallSnapshot(providerID: providerID, entrance: entrance, startedAt: clock())
    }

    /// 配置门禁：缝隙返回 nil 视为配置缺失（dependencyUnavailable，
    /// details.reason = configurationMissing），处理器零触达。
    private func loadConfiguration(
        providerID: ProviderID, contract: ScreenshotServiceContractKind
    ) async throws -> ScreenshotProviderConfiguration {
        do {
            guard let configuration = try await configurations.configuration(
                providerID: providerID, contract: contract) else {
                throw PluginError.dependencyUnavailable(
                    "提供方配置缺失：\(providerID.rawValue)",
                    details: .object([
                        "reason": .string("configurationMissing"),
                        "contractID": .string(contract.contractID.rawValue),
                        "providerID": .string(providerID.rawValue)
                    ]))
            }
            return configuration
        } catch let error as PluginError {
            throw error
        } catch is CancellationError {
            throw PluginError.cancelled("读取提供方配置已取消")
        } catch {
            throw PluginError.dependencyUnavailable("提供方配置读取失败")
        }
    }

    /// 成功记账：序号单调递增；超限按插入序淘汰最旧条目。
    private func recordSuccess(
        _ snapshot: CallSnapshot,
        contract: ScreenshotServiceContractKind,
        dedupeKey: String?,
        summary: String,
        outcomeDescription: String
    ) {
        let now = clock()
        let entry = ScreenshotServiceHistoryEntry(
            sequence: nextSequence,
            timestamp: now,
            entrance: snapshot.entrance,
            contractKind: contract,
            contractID: contract.contractID,
            providerID: snapshot.providerID,
            dedupeKey: dedupeKey,
            summary: summary,
            outcomeDescription: outcomeDescription,
            durationMilliseconds: Int64(
                (now.timeIntervalSince(snapshot.startedAt) * 1000).rounded()))
        nextSequence += 1
        entries.append(entry)
        if entries.count > historyLimit {
            entries.removeFirst(entries.count - historyLimit)
        }
    }

    /// 脱敏摘要（OCR）：只含块/行/字符计数，不含识别正文。
    private static func ocrSummary(_ response: OCRRecognizeResponse) -> String {
        let lineCount = response.blocks.reduce(0) { $0 + $1.lines.count }
        let charCount = response.plainText.unicodeScalars.count
        return "blocks=\(response.blocks.count) lines=\(lineCount) chars=\(charCount)"
    }

    /// 脱敏摘要（翻译）：只含字符计数、状态与序号。
    private static func translationSummary(_ response: TranslationResponse) -> String {
        let charCount = response.translatedText.unicodeScalars.count
        return "chars=\(charCount) status=\(response.completionStatus.rawValue) "
            + "lastSeq=\(response.lastSeq)"
    }

    /// 脱敏摘要（上传成功）：只含对象键/对象标识与终态，
    /// 不含访问 URL（可能含签名参数）与任何凭据。
    private static func uploadSummary(_ success: UploadSuccessResponse) -> String {
        "objectKey=\(success.objectKey) objectID=\(success.objectID) outcome=committed"
    }

    /// 未注册契约错误：dependencyUnavailable + 结构化 reason。
    private static func unregisteredContract(
        contract: ScreenshotServiceContractKind
    ) -> PluginError {
        PluginError.dependencyUnavailable(
            "该契约没有已注册的提供方",
            details: .object([
                "reason": .string("providerNotRegisteredForContract"),
                "contractID": .string(contract.contractID.rawValue)
            ]))
    }

    /// 快照与存储不一致时的防御拒绝（激活解析后提供方必在册，
    /// 此路径仅作结构完备兜底，文案与未注册契约区分）。
    private static func providerMissing(
        contract: ScreenshotServiceContractKind
    ) -> PluginError {
        PluginError.dependencyUnavailable(
            "该契约的激活提供方不可用",
            details: .object([
                "reason": .string("activeProviderMissing"),
                "contractID": .string(contract.contractID.rawValue)
            ]))
    }
}
