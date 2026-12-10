//
// AppleTranslationBackend.swift
// MacTool 插件平台 · PlatformServices 模块 · Providers/Translation（T52）
//
// 系统 Apple Translation 适配（编译面；真实翻译不在本波次测试内调用）：
// - 以系统 `TranslationSession` 实现后端缝隙；macOS 15 可用性守卫，运行
//   时不可用（或当前公开会话构造不可用）时以结构化 `dependencyUnavailable`
//   明确拒绝，不降级冒充；
// - 语言标签映射口径：契约标签经 `Locale.Language(identifier:)` 映射为
//   系统语言；响应 `sourceLanguage` 经 languageCode(+script) 拼回契约标签
//   样式回填（回填合法性仍由响应 DTO 构造校验）；
// - 会话配置口径：纯代码路径以 `TranslationSession` 会话构造为准；当前公开
//   构造（`init(installedSource:target:)`，macOS 26+）要求已知源语言——源
//   语言为空（请求自动检测）时本适配以 dependencyUnavailable 明确拒绝并
//   在此处冻结该口径，不伪造检测结果、不静默改用近似源语言。系统 15–25 的
//   纯代码公开会话构造在本 SDK 公开面不可用，同理明确拒绝（见 makeSession）；
// - 领域/术语提示：系统代码 API 无对应参数槽位；选项经后端缝隙如实透传至
//   本层后本实现忽略，不伪造术语约束语义（Provider 层"原样透传至后端选项"
//   由假后端测试冻结）；
// - 流式口径：系统 API 只提供整句/批译，无 token 级增量。流式实现以整句
//   译文产出单一终帧（seq 1、isFinal true）并如实回填检测语言，不拆分
//   伪造增量帧序号；若整句超契约单帧上限，由组装器以 limitExceeded 明确
//   拒绝（见 Provider 组装违约通道），不在适配层静默分片；
// - 系统错误映射冻结：CancellationError 与已取消会话
//   （TranslationError.alreadyCancelled，macOS 26+）→ .cancelled；其余
//   TranslationError（unsupported*/unableToIdentifyLanguage/
//   nothingToTranslate/internalError，及 macOS 26+ 的 notInstalled）→
//   .providerError。系统 API 无断流/期限/截断的细分信号，不臆测发明。
//

import Foundation
import PluginSDK
import Translation

/// 系统 Apple Translation 适配后端。
public struct AppleTranslationBackend: TranslationBackend, Sendable {
    /// 公开构造（无状态）。
    public init() {}

    // MARK: - TranslationBackend

    public func translateNonStreaming(
        text: String, options: TranslationBackendOptions
    ) async throws -> TranslationBackendOutcome {
        let (translatedText, detected) = try await translateWhole(
            text: text, options: options)
        return TranslationBackendOutcome(
            text: translatedText, detectedSourceLanguage: detected)
    }

    public func translateStreaming(
        text: String,
        options: TranslationBackendOptions,
        emit: @escaping @Sendable (TranslationBackendFrame) async throws -> Void
    ) async throws -> String? {
        let (translatedText, detected) = try await translateWhole(
            text: text, options: options)
        try await emit(
            TranslationBackendFrame(seq: 1, deltaText: translatedText, isFinal: true))
        return detected
    }

    // MARK: - 会话与整句翻译

    /// 整句翻译：先过 macOS 15 可用性守卫（类型引用只出现在守卫内，
    /// 部署目标 14.0 下公开签名不暴露仅 15+ 可用的系统类型）→ 建会话 →
    /// `translate` → (译文, 检测源语言标签)。
    private func translateWhole(
        text: String, options: TranslationBackendOptions
    ) async throws -> (text: String, detectedSourceLanguage: String?) {
        guard #available(macOS 15.0, *) else {
            throw PluginError.dependencyUnavailable(
                "系统翻译框架需要 macOS 15 或更高版本")
        }
        return try await translateWhole15plus(text: text, options: options)
    }

    /// macOS 15+ 整句翻译（本方法可用性与系统类型可用性对齐）。
    @available(macOS 15.0, *)
    private func translateWhole15plus(
        text: String, options: TranslationBackendOptions
    ) async throws -> (text: String, detectedSourceLanguage: String?) {
        let session = try Self.makeSession(options: options)
        do {
            let response = try await session.translate(text)
            return (response.targetText, Self.contractTag(from: response.sourceLanguage))
        } catch {
            throw Self.backendError(for: error)
        }
    }

    /// 会话构造（公开构造口径冻结，见文件头注释）：
    /// - macOS 15–25：当前 SDK 公开面无纯代码会话构造 → dependencyUnavailable；
    /// - macOS 26+ 且源语言已知：installedSource 构造；源语言为空同理拒绝。
    @available(macOS 15.0, *)
    private static func makeSession(
        options: TranslationBackendOptions
    ) throws -> TranslationSession {
        guard #available(macOS 26.0, *) else {
            throw PluginError.dependencyUnavailable(
                "macOS 15–25 无纯代码公开会话构造，本适配明确拒绝，不降级冒充")
        }
        guard let sourceRaw = options.sourceLanguage, !sourceRaw.isEmpty else {
            throw PluginError.dependencyUnavailable(
                "系统公开会话构造要求已知源语言；空源自动检测无纯代码公开"
                    + "会话口径，本适配不伪造检测结果")
        }
        return TranslationSession(
            installedSource: Locale.Language(identifier: sourceRaw),
            target: Locale.Language(identifier: options.targetLanguage)
        )
    }

    /// 系统语言 → 契约标签（languageCode 拼 script；非法形态由 DTO 拒绝）。
    private static func contractTag(from language: Locale.Language) -> String? {
        guard let code = language.languageCode?.identifier, !code.isEmpty else {
            return nil
        }
        if let script = language.script?.identifier, !script.isEmpty {
            return "\(code)-\(script)"
        }
        return code
    }

    /// 系统错误 → 后端中断分类（冻结映射，见文件头注释）。
    static func backendError(for error: any Error) -> TranslationBackendError {
        if error is CancellationError { return .cancelled }
        guard #available(macOS 15.0, *) else { return .providerError }
        return backendError15plus(error)
    }

    /// macOS 15+ 系统错误分类（系统类型引用只出现在本守卫内）。
    @available(macOS 15.0, *)
    private static func backendError15plus(
        _ error: any Error
    ) -> TranslationBackendError {
        guard let translationError = error as? TranslationError else {
            return .providerError
        }
        if #available(macOS 26.0, *),
            TranslationError.alreadyCancelled ~= translationError {
            return .cancelled
        }
        return .providerError
    }
}
