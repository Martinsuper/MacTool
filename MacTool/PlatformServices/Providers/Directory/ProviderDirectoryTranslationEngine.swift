//
// ProviderDirectoryTranslationEngine.swift
// MacTool 插件平台 · PlatformServices 模块 · Providers/Directory（T55）
//
// 翻译族远程引擎（T55-08..T55-13）：共用骨架发送，族内映射分离：
// - 请求映射按 `requestMappingID` 分派（各家最小形态冻结于定义
//   文件注释）：DeepL `text[]/target_lang`、DeepLX
//   `text/source_lang/target_lang`、OpenAI/DeepSeek/Claude 对话
//   `messages` 嵌套、自定义端点契约字段直映。源语言可空（自动
//   检测由各家缺省表达）、领域/术语提示只在对应形态携带；
// - 响应映射复用契约组装口径：多帧形态经 T52
//   `TranslationStreamAssembler` 逐帧组装后以
//   `TranslationResponse(assembling:)` 收尾（见终帧 completed；
//   未见终帧 incomplete + 冻结原因；零帧走失败通道，见 T52 本体
//   注释）；单帧形态把提供方整段译文合成序号 1 的终帧（`lastSeq=1`，
//   不伪造多帧序号），`finishReason` 为长度类时合成非终帧并以
//   `truncated` 未完成收尾，译文文本绝不被伪装为完整结果；
// - 错误分类冻结（与 T52 口径一致）：传输失败经
//   `TranslationBackendError` 五类中转后调用
//   `AppleTranslationProvider.pluginError(for:)` 冻结映射（断开→
//   businessFailure、期限→deadlineExceeded、取消→cancelled、
//   截断→quotaExceeded、提供者错误→businessFailure）；组装/契约
//   拒绝经同一冻结入口转 `invalidState` 并附结构化 details；
//   HTTP 4xx/5xx 零译文同归 `businessFailure/never` 并附状态码
//   细节；取消在触达传输前生效，传输中取消单次调用即停；
// - 本骨架为单次请求/响应：流式多帧由响应 `chunks` 形态在映射层
//   组装兑现，不另设流式传输通道（诚实边界见定义文件）。
//
// 模块边界：本文件只允许 import PluginSDK 与 Foundation。
//

import Foundation
import PluginSDK

/// 翻译扩展提供方：绑定目录定义 + 远程配置 + 引擎，经契约
/// `invoke(_:context:)` 暴露（与 T52 本地提供方同一方法面）。
public struct ProviderDirectoryTranslationProvider: ServiceProvider {
    public typealias Input = TranslationRequest
    public typealias Output = TranslationResponse

    /// 本提供方定义（族必须为翻译，构造时校验）。
    public let definition: ProviderDirectoryDefinition
    /// 远程配置（端点覆盖与凭据绑定）。
    public let configuration: ProviderDirectoryRemoteConfiguration
    private let executor: ProviderDirectoryRemoteExecutor

    public init(
        definition: ProviderDirectoryDefinition,
        configuration: ProviderDirectoryRemoteConfiguration,
        executor: ProviderDirectoryRemoteExecutor
    ) throws {
        guard definition.family == .translation else {
            throw PluginError.invalidState("翻译提供方定义族不符")
        }
        self.definition = definition
        self.configuration = configuration
        self.executor = executor
    }

    /// 由目录按 ProviderID 构造；缺失定义以结构化错误拒绝（不假成功）。
    public init(
        providerID: ProviderID,
        directory: ProviderDirectory,
        configuration: ProviderDirectoryRemoteConfiguration,
        executor: ProviderDirectoryRemoteExecutor
    ) throws {
        guard let definition = directory.definition(providerID: providerID) else {
            throw PluginError.invalidState("翻译提供方不在扩展目录中")
        }
        try self.init(definition: definition, configuration: configuration, executor: executor)
    }

    public func invoke(
        _ input: TranslationRequest,
        context: any OperationContext
    ) async throws -> TranslationResponse {
        try context.checkCancellation()
        let operationID = context.identity.operationID

        let bodyObject = try Self.requestBody(definition: definition, request: input)
        let body = try JSONEncoder().encode(bodyObject)
        let urlString = executor.resolvedURLString(
            definition: definition, configuration: configuration)
        let headers = [ProviderDirectoryHTTPHeaderField(name: "Content-Type", value: "application/json")]

        let response: ProviderDirectoryHTTPResponse
        do {
            response = try await executor.sendOnce(
                definition: definition, configuration: configuration,
                urlString: urlString, headers: headers, body: body)
        } catch let error as PluginError {
            throw error
        } catch is CancellationError {
            throw AppleTranslationProvider.pluginError(for: .cancelled, operationID: operationID)
        } catch let failure as ProviderDirectoryTransportFailure {
            throw AppleTranslationProvider.pluginError(
                for: Self.backendError(of: failure), operationID: operationID)
        }
        try context.checkCancellation()

        switch response.statusCode {
        case 200...299:
            break
        case 500...599:
            throw PluginError.businessFailure(
                "翻译服务暂时不可用（状态码 \(response.statusCode)）",
                retry: .never, operationID: operationID,
                details: Self.statusDetails(response.statusCode, token: "http_server_error"))
        case 400...499:
            throw PluginError.businessFailure(
                "翻译请求被远端明确拒绝（状态码 \(response.statusCode)）",
                retry: .never, operationID: operationID,
                details: Self.statusDetails(response.statusCode, token: "http_client_error"))
        default:
            throw PluginError.businessFailure(
                "翻译收到未预期状态码（\(response.statusCode)）",
                retry: .never, operationID: operationID,
                details: Self.statusDetails(response.statusCode, token: "http_unexpected_status"))
        }

        return try Self.mapResponse(
            definition: definition, body: response.body, operationID: operationID)
    }

    // MARK: - 请求映射

    /// 请求体映射：源文本/目标语言为全族公共语义，各家键名与嵌套
    /// 按公开惯例最小形态（见定义文件注释）；`stream` 恒 false
    /// （本骨架单次响应，流式在响应映射层组装）。
    static func requestBody(definition: ProviderDirectoryDefinition, request: TranslationRequest) throws -> JSONValue {
        let hints: [String: JSONValue] = [
            "domainHint": request.domainHint.map(JSONValue.string) ?? .null,
            "terminologyHints": .array(request.terminologyHints.map(JSONValue.string))
        ]
        switch definition.requestMappingID {
        case "translation.deepl.request.v1":
            var fields: [String: JSONValue] = [
                "text": .array([.string(request.sourceText)]),
                "target_lang": .string(request.targetLanguage),
                "context": request.domainHint.map(JSONValue.string) ?? .null
            ]
            if let sourceLanguage = request.sourceLanguage {
                fields["source_lang"] = .string(sourceLanguage)
            }
            return .object(fields)
        case "translation.deeplx.request.v1":
            var fields: [String: JSONValue] = [
                "text": .string(request.sourceText),
                "source_lang": .string(request.sourceLanguage ?? "auto"),
                "target_lang": .string(request.targetLanguage)
            ]
            fields.merge(hints) { _, new in new }
            return .object(fields)
        case "translation.openai.request.v1", "translation.deepseek.request.v1":
            let model = definition.requestMappingID.hasPrefix("translation.openai")
                ? "gpt-4o-mini" : "deepseek-chat"
            return .object([
                "model": .string(model),
                "messages": .array([
                    .object([
                        "role": .string("system"),
                        "content": .string("Translate to \(request.targetLanguage)")
                    ]),
                    .object([
                        "role": .string("user"),
                        "content": .string(request.sourceText)
                    ])
                ]),
                "stream": .bool(false)
            ])
        case "translation.claude.request.v1":
            return .object([
                "model": .string("claude-sonnet-4-5"),
                "max_tokens": .number(.int(4096)),
                "messages": .array([.object([
                    "role": .string("user"),
                    "content": .string("Translate to \(request.targetLanguage): \(request.sourceText)")
                ])])
            ])
        case "translation.custom.request.v1":
            var fields: [String: JSONValue] = [
                "sourceText": .string(request.sourceText),
                "targetLanguage": .string(request.targetLanguage),
                "isStreaming": .bool(request.isStreaming)
            ]
            if let sourceLanguage = request.sourceLanguage {
                fields["sourceLanguage"] = .string(sourceLanguage)
            }
            fields.merge(hints) { _, new in new }
            return .object(fields)
        default:
            throw PluginError.invalidState("翻译请求映射未实现")
        }
    }

    // MARK: - 响应映射

    /// 响应映射：优先多帧 `chunks` 组装口径，其次单帧最小形态。
    /// 文本提取容忍三类公开惯例嵌套（直映字段 `translatedText`、
    /// DeepL `translations[0].text`、对话 `choices[0].message.content`
    /// / `content`）。畸形 JSON/缺文本 → `invalidState`（details
    /// `malformedResponse`）；组装违约 → T52 冻结 `invalidState`。
    static func mapResponse(
        definition: ProviderDirectoryDefinition,
        body: Data,
        operationID: OperationID?
    ) throws -> TranslationResponse {
        let root: JSONValue
        do {
            root = try StrictJSON.parse(body)
        } catch {
            throw malformed(operationID: operationID)
        }
        guard case .object = root else {
            throw malformed(operationID: operationID)
        }
        let detected = translationString(root["detectedSourceLanguage"])
            ?? translationString(root["sourceLanguage"])

        // 多帧形态：复用 T52 组装器（契约连续性口径）。
        if let chunksValue = root["chunks"], case .array(let chunkValues) = chunksValue {
            return try mapChunks(
                chunkValues, detected: detected, operationID: operationID)
        }

        guard let text = extractedText(root, primaryKey: definition.responseTextKey) else {
            throw malformed(operationID: operationID)
        }
        let finishReason = translationString(root["finishReason"])
            ?? translationString(root["finish_reason"])
            ?? translationString(root["stopReason"])
        let truncated = ["length", "max_tokens", "truncated"].contains(finishReason ?? "")
        // 单帧组装：序号 1 单帧（终帧或截断非终帧），不伪造多帧序号。
        let assembler = TranslationStreamAssembler()
        do {
            try assembler.append(TranslationBackendFrame(
                seq: 1, deltaText: text, isFinal: !truncated))
        } catch let error as TranslationContractError {
            throw AppleTranslationProvider.pluginError(
                for: error, operationID: operationID)
        }
        let assembly: TranslationAssembly
        do {
            assembly = try assembler.assembly()
            return try TranslationResponse(
                assembling: assembly,
                detectedSourceLanguage: detected,
                incompleteReason: truncated ? .truncated : nil)
        } catch let error as TranslationContractError {
            throw AppleTranslationProvider.pluginError(
                for: error, operationID: operationID)
        }
    }

    /// 多帧组装：逐帧经 T52 组装器，收尾口径与 T52 本体一致
    /// （终帧 completed；未见终帧 incomplete/providerError；
    /// 零判定中无帧数组视同畸形走 invalidState）。
    private static func mapChunks(
        _ chunkValues: [JSONValue],
        detected: String?,
        operationID: OperationID?
    ) throws -> TranslationResponse {
        let assembler = TranslationStreamAssembler()
        for chunkValue in chunkValues {
            guard case .object = chunkValue,
                let seqNumber = translationNumber(chunkValue["seq"]),
                let delta = translationString(chunkValue["deltaText"])
                    ?? translationString(chunkValue["text"]),
                let finalValue = chunkValue["isFinal"] ?? chunkValue["final"],
                case .bool(let isFinal) = finalValue
            else {
                throw malformed(operationID: operationID)
            }
            do {
                try assembler.append(TranslationBackendFrame(
                    seq: Int(seqNumber), deltaText: delta, isFinal: isFinal))
            } catch let error as TranslationContractError {
                throw AppleTranslationProvider.pluginError(
                    for: error, operationID: operationID)
            }
        }
        if assembler.isEmpty {
            throw malformed(operationID: operationID)
        }
        let assembly: TranslationAssembly
        do {
            assembly = try assembler.assembly()
        } catch let error as TranslationContractError {
            throw AppleTranslationProvider.pluginError(
                for: error, operationID: operationID)
        }
        do {
            return try TranslationResponse(
                assembling: assembly,
                detectedSourceLanguage: detected,
                incompleteReason: assembly.sawFinalChunk ? nil : .providerError)
        } catch let error as TranslationContractError {
            throw AppleTranslationProvider.pluginError(
                for: error, operationID: operationID)
        }
    }

    /// 文本提取：按公开惯例优先级尝试直映、DeepL 嵌套与对话嵌套。
    private static func extractedText(_ root: JSONValue, primaryKey: String) -> String? {
        if let text = translationString(root[primaryKey]) { return text }
        if let text = translationString(root["translatedText"]) { return text }
        if let translations = root["translations"], case .array(let items) = translations,
            let first = items.first {
            if let text = translationString(first) { return text }
            if case .object = first,
                let text = translationString(first["text"])
                    ?? translationString(first["translated_text"]) {
                return text
            }
        }
        if let choices = root["choices"], case .array(let items) = choices,
            let first = items.first, case .object = first {
            if let message = first["message"], case .object = message,
                let text = translationString(message["content"]) {
                return text
            }
            if let text = translationString(first["text"]) { return text }
        }
        if let message = root["message"], case .object = message,
            let text = translationString(message["content"]) {
            return text
        }
        if let content = root["content"] {
            if let text = translationString(content) { return text }
            if case .array(let items) = content, let first = items.first,
                case .object = first, let text = translationString(first["text"]) {
                return text
            }
        }
        return translationString(root["text"])
    }

    // MARK: - 错误分类（冻结，经 T52 五类中转）

    /// 引擎传输失败 → T52 后端五类（冻结对应关系）。
    static func backendError(of failure: ProviderDirectoryTransportFailure) -> TranslationBackendError {
        switch failure {
        case .connectionLost: return .disconnected
        case .deadlineExceeded: return .deadlineExceeded
        case .cancelledAfterDispatch: return .cancelled
        case .providerTimeout: return .deadlineExceeded
        case .definiteFailure: return .disconnected
        }
    }

    static func statusDetails(_ statusCode: Int, token: String) -> JSONValue {
        .object([
            "error": .string(token),
            "statusCode": .number(.int(Int64(statusCode)))
        ])
    }

    static func malformed(operationID: OperationID?) -> PluginError {
        PluginError.invalidState(
            "翻译响应不符合契约", operationID: operationID,
            details: .object(["error": .string("malformedResponse")]))
    }
}

// MARK: - 最小形态读取辅助（文件内）

private func translationString(_ value: JSONValue?) -> String? {
    guard let value, case .string(let text) = value else { return nil }
    return text
}

private func translationNumber(_ value: JSONValue?) -> Double? {
    guard let value, case .number(let number) = value else { return nil }
    return number.doubleValue
}
