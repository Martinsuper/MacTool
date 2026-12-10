//
// AppleTranslationProvider.swift
// MacTool 插件平台 · PlatformServices 模块 · Providers/Translation（T52）
//
// 首个翻译 Provider 本体（实现冻结契约 `mactool.service.translation` 的
// `translate` 方法，副作用 pure）：
// - `providerID` 与 ProviderCatalog 首批 T52 条目一致
//   （`mactool.provider.translation.apple`，能力 `translation.translate`）；
// - 经注入后端缝隙执行翻译：源语言可空（自动检测透传）、目标语言必填保持
//   请求 DTO 口径、领域/术语提示原样透传后端选项；
// - 流式路径经 TranslationStreamAssembler 按契约口径组装：见到终帧即
//   completed；后端中断且已有部分译文以 incomplete + 原因表达，绝不伪装
//   完整；零译文（含流正常收尾却无一帧）不构造 incomplete 空响应，改走
//   结构化 PluginError 失败通道；
// - 非流式路径以契约既定形态表达：无流式帧、以完整译文给出且 `lastSeq = 0`，
//   不伪造增量序号；后端中断（此时无部分译文）同样走 PluginError 失败通道；
// - 响应一律经契约 DTO 构造校验（completed 与 incomplete 互斥由 DTO 强制，
//   Provider 不绕过）；组装违约（跳号/重复/终帧后追加/帧本身非法）以
//   PluginError.invalidState + 结构化 details 明确拒绝；
// - 映射表冻结（见下方三个静态映射函数注释），由单元测试逐项锁定。
//
// 装配桥接归宿主层：本文件只实现 ServiceProvider，不导入 PluginKernel/
// ExtensionTransport；宿主把本类型绑定到 ServiceDefinition 后经内核路由。
//
// swiftlint:disable force_try
// 理由：提供方与能力标识均为冻结目录字面量，构造失败属编程错误。

import Foundation
import PluginSDK

/// Apple Translation Provider：T52 首批本地翻译实现。
public final class AppleTranslationProvider: ServiceProvider, @unchecked Sendable {
    public typealias Input = TranslationRequest
    public typealias Output = TranslationResponse

    /// Provider ID：与冻结目录首批 T52 条目一致（`mactool.provider.translation.apple`）。
    public static let providerID: ProviderID = try! ProviderID(
        "mactool.provider.translation.apple")

    /// 声明能力：与冻结目录首批 T52 条目一致（`translation.translate`）。
    public static let declaredCapabilities: [CapabilityID] = [
        try! CapabilityID("translation.translate")
    ]

    /// 冻结服务定义：契约/版本/方法/副作用取自冻结契约常量，
    /// 输入输出 schema 取自契约冻结 schema（不另行拼凑）。
    public static let serviceDefinition = ServiceDefinition<TranslationRequest, TranslationResponse>(
        contractID: TranslationServiceContract.contractID,
        contractVersion: TranslationServiceContract.contractVersion,
        methodID: TranslationServiceContract.methodID,
        inputSchema: TranslationServiceContract.requestSchema,
        outputSchema: TranslationServiceContract.responseSchema,
        effect: TranslationServiceContract.effect
    )

    private let backend: any TranslationBackend

    /// 公开构造：注入后端缝隙（生产默认 AppleTranslationBackend，测试注入假后端）。
    public init(backend: any TranslationBackend) {
        self.backend = backend
    }

    /// 便捷构造：使用系统 Apple Translation 适配后端。
    public convenience init() {
        self.init(backend: AppleTranslationBackend())
    }

    // MARK: - 冻结映射表

    /// 后端中断五类 → 契约未完成原因（有部分译文时）：
    /// disconnected→disconnected、deadlineExceeded→deadlineExceeded、
    /// cancelled→cancelled、truncated→truncated、providerError→providerError。
    public static func incompleteReason(
        for failure: TranslationBackendError
    ) -> TranslationIncompleteReason {
        switch failure {
        case .disconnected: return .disconnected
        case .deadlineExceeded: return .deadlineExceeded
        case .cancelled: return .cancelled
        case .truncated: return .truncated
        case .providerError: return .providerError
        }
    }

    /// 后端中断五类 → 结构化失败（零译文时，禁止构造 incomplete 空响应）：
    /// disconnected→businessFailure(never)、deadlineExceeded→deadlineExceeded(never)、
    /// cancelled→cancelled(never)、truncated→quotaExceeded(never)、
    /// providerError→businessFailure(never)。
    /// 宿主可进一步收紧重试建议；Provider 不单方声明 safe。
    public static func pluginError(
        for failure: TranslationBackendError, operationID: OperationID? = nil
    ) -> PluginError {
        switch failure {
        case .disconnected:
            return PluginError.businessFailure(
                "翻译后端连接中断，尚未产生译文", operationID: operationID)
        case .deadlineExceeded:
            return PluginError.deadlineExceeded(
                "翻译后端超过操作期限，尚未产生译文", operationID: operationID)
        case .cancelled:
            return PluginError.cancelled(
                "翻译已取消，尚未产生译文", operationID: operationID)
        case .truncated:
            return PluginError.quotaExceeded(
                "翻译后端截断输出（长度/配额上限），尚未产生译文", operationID: operationID)
        case .providerError:
            return PluginError.businessFailure(
                "翻译后端报错，尚未产生译文", operationID: operationID)
        }
    }

    /// 契约组装/构造拒绝 → PluginError.invalidState（结构化 details，
    /// 字段形状冻结：error 为契约错误案例名，其余为案例携带值）。
    public static func pluginError(
        for contractError: TranslationContractError, operationID: OperationID? = nil
    ) -> PluginError {
        let details: JSONValue
        switch contractError {
        case .invalidSequence(let seq):
            details = .object(["error": .string("invalidSequence"), "seq": .number(.int(Int64(seq)))])
        case .sequenceGap(let expected, let actual):
            details = .object([
                "error": .string("sequenceGap"),
                "expected": .number(.int(Int64(expected))),
                "actual": .number(.int(Int64(actual)))
            ])
        case .duplicateOrOutOfOrderSequence(let seq):
            details = .object([
                "error": .string("duplicateOrOutOfOrderSequence"),
                "seq": .number(.int(Int64(seq)))
            ])
        case .chunkAfterFinal:
            details = .object(["error": .string("chunkAfterFinal")])
        case .emptyDeltaText(let seq):
            details = .object(["error": .string("emptyDeltaText"), "seq": .number(.int(Int64(seq)))])
        case .limitExceeded(let field, let limit):
            details = .object([
                "error": .string("limitExceeded"),
                "field": .string(field),
                "limit": .number(.int(Int64(limit)))
            ])
        case .invalidSourceText:
            details = .object(["error": .string("invalidSourceText")])
        case .invalidLanguageTag(let field, let value):
            details = .object([
                "error": .string("invalidLanguageTag"),
                "field": .string(field),
                "value": .string(value)
            ])
        case .duplicateTerminologyHint(let hint):
            details = .object(["error": .string("duplicateTerminologyHint"), "hint": .string(hint)])
        case .inconsistentCompletionStatus:
            details = .object(["error": .string("inconsistentCompletionStatus")])
        }
        return PluginError.invalidState(
            "翻译组装被拒绝：\(contractError)", operationID: operationID, details: details)
    }

    // MARK: - ServiceProvider

    /// 执行翻译：入口先检查取消；源/目标语言与领域/术语提示原样映射后端选项。
    public func invoke(
        _ input: TranslationRequest, context: any OperationContext
    ) async throws -> TranslationResponse {
        try context.checkCancellation()
        let operationID = context.identity.operationID
        let options = TranslationBackendOptions(
            sourceLanguage: input.sourceLanguage,
            targetLanguage: input.targetLanguage,
            domainHint: input.domainHint,
            terminologyHints: input.terminologyHints
        )
        if input.isStreaming {
            return try await invokeStreaming(
                sourceText: input.sourceText, options: options, context: context)
        }
        return try await invokeNonStreaming(
            sourceText: input.sourceText, options: options, operationID: operationID)
    }

    /// 非流式路径：无流式帧，`lastSeq = 0`，不伪造增量序号；
    /// 后端中断即整体失败（此时无部分译文），映射结构化 PluginError。
    private func invokeNonStreaming(
        sourceText: String, options: TranslationBackendOptions, operationID: OperationID
    ) async throws -> TranslationResponse {
        do {
            let outcome = try await backend.translateNonStreaming(
                text: sourceText, options: options)
            do {
                // completed 互斥与检测标签合法性由 DTO 构造强制；非法检测
                // 标签不能被吞掉改写，收口为 invalidState 失败通道。
                return try TranslationResponse(
                    translatedText: outcome.text,
                    detectedSourceLanguage: outcome.detectedSourceLanguage,
                    completionStatus: .completed,
                    incompleteReason: nil,
                    lastSeq: 0
                )
            } catch let error as TranslationContractError {
                throw Self.pluginError(for: error, operationID: operationID)
            }
        } catch let error as TranslationBackendError {
            throw Self.pluginError(for: error, operationID: operationID)
        } catch let error as PluginError {
            throw error
        } catch is CancellationError {
            throw Self.pluginError(for: .cancelled, operationID: operationID)
        } catch {
            throw Self.pluginError(for: .providerError, operationID: operationID)
        }
    }

    /// 流式路径：逐帧组装后按终态收尾——
    /// 见终帧 → completed；后端中断且已有部分译文 → incomplete + 冻结原因
    /// （流正常收尾却未见终帧同理记 providerError）；零译文（含无任何帧
    /// 的正常收尾）不构造 incomplete 空响应，走 PluginError 失败通道。
    private func invokeStreaming(
        sourceText: String, options: TranslationBackendOptions, context: any OperationContext
    ) async throws -> TranslationResponse {
        let operationID = context.identity.operationID
        let assembler = TranslationStreamAssembler()
        var backendFailure: TranslationBackendError?
        var detectedSourceLanguage: String?
        do {
            detectedSourceLanguage = try await backend.translateStreaming(
                text: sourceText, options: options
            ) { frame in
                // 组装违约（契约错误）与取消检查的错误须经 emit 传播回后端，
                // 后端不得继续产出；Provider 在下方统一收口。
                try assembler.append(frame)
                try context.checkCancellation()
            }
        } catch let error as TranslationBackendError {
            backendFailure = error
        } catch let error as TranslationContractError {
            throw Self.pluginError(for: error, operationID: operationID)
        } catch let error as PluginError where error.kind == .cancelled {
            backendFailure = .cancelled
        } catch is CancellationError {
            backendFailure = .cancelled
        } catch {
            backendFailure = .providerError
        }

        let assembly = try assembler.assembly()
        if assembly.sawFinalChunk {
            return try makeStreamingResponse(
                assembling: assembly, detected: detectedSourceLanguage,
                reason: nil, operationID: operationID)
        }
        if assembler.isEmpty {
            throw Self.pluginError(
                for: backendFailure ?? .providerError, operationID: operationID)
        }
        let reason = backendFailure.map(Self.incompleteReason(for:))
            ?? TranslationIncompleteReason.providerError
        return try makeStreamingResponse(
            assembling: assembly, detected: detectedSourceLanguage,
            reason: reason, operationID: operationID)
    }

    /// 经契约组装构造终态响应；DTO 拒绝收口为 invalidState 失败通道。
    private func makeStreamingResponse(
        assembling assembly: TranslationAssembly,
        detected: String?,
        reason: TranslationIncompleteReason?,
        operationID: OperationID
    ) throws -> TranslationResponse {
        do {
            return try TranslationResponse(
                assembling: assembly,
                detectedSourceLanguage: detected,
                incompleteReason: reason
            )
        } catch let error as TranslationContractError {
            throw Self.pluginError(for: error, operationID: operationID)
        }
    }
}

// swiftlint:enable force_try
