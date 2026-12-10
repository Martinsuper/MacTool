//
// TranslationBackend.swift
// MacTool 插件平台 · PlatformServices 模块 · Providers/Translation（T52）
//
// AppleTranslationProvider 的可注入后端缝隙（只读消费 ServiceContracts 冻结
// 契约；本文件不定义新的对外 DTO，只承载后端选项、后端增量帧与后端中断
// 分类）：
// - 源语言可空（后端自动检测透传）、目标语言必填；领域/术语提示原样透传
//   至后端选项，由具体后端决定消费口径（Apple 适配见 AppleTranslationBackend
//   的注释声明）；
// - 后端中断分五类（TranslationBackendError），与契约
//   TranslationIncompleteReason 一一对应；"有部分译文 → incomplete+原因、
//   零译文 → 结构化 PluginError" 的后处理映射表冻结在 AppleTranslationProvider，
//   本文件只冻结分类本身；
// - 测试全部经假后端（见 TranslationProviderTests），严禁真实翻译服务调用。
//

import Foundation
import PluginSDK

/// 后端翻译选项：Provider 从 `TranslationRequest` 原样映射。
/// 校验由契约 DTO 在入口完成（标签合法性、提示上限与去重），本类型不重复
/// 校验，只保证透传不改值。
public struct TranslationBackendOptions: Sendable, Hashable {
    /// 源语言标签；nil 表示自动检测（沿用请求口径原样透传）。
    public let sourceLanguage: String?
    /// 目标语言标签（必填，已由请求 DTO 校验）。
    public let targetLanguage: String
    /// 领域提示；nil 表示无提示。
    public let domainHint: String?
    /// 术语提示列表（原样透传、保序）。
    public let terminologyHints: [String]

    /// 公开构造：各分量须已由调用方校验（契约请求 DTO 保证）。
    public init(
        sourceLanguage: String?,
        targetLanguage: String,
        domainHint: String?,
        terminologyHints: [String]
    ) {
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.domainHint = domainHint
        self.terminologyHints = terminologyHints
    }
}

/// 后端增量帧：序号、增量文本与终帧标记。
/// 组装连续性验收在 TranslationStreamAssembler 复用契约口径；本结构只承载
/// 后端原样产出，不在本层提前判定（坏帧由组装器以契约错误拒绝）。
public struct TranslationBackendFrame: Sendable, Hashable {
    /// 后端宣称序号（契约口径：从 1 起连续递增）。
    public let seq: Int
    /// 后端宣称增量译文片段。
    public let deltaText: String
    /// 后端宣称是否终帧。
    public let isFinal: Bool

    /// 公开构造（不校验：坏帧的拒绝语义归组装器与契约 DTO）。
    public init(seq: Int, deltaText: String, isFinal: Bool) {
        self.seq = seq
        self.deltaText = deltaText
        self.isFinal = isFinal
    }
}

/// 非流式后端 outcome：完整译文与后端报告的源语言（可缺省）。
public struct TranslationBackendOutcome: Sendable, Hashable {
    /// 完整译文。
    public let text: String
    /// 后端报告的源语言标签；未报告时为 nil（响应中缺省透传）。
    public let detectedSourceLanguage: String?

    /// 公开构造。
    public init(text: String, detectedSourceLanguage: String? = nil) {
        self.text = text
        self.detectedSourceLanguage = detectedSourceLanguage
    }
}

/// 后端中断分类：与契约 `TranslationIncompleteReason` 五类一一对应
/// （映射表见 AppleTranslationProvider，冻结并由测试逐项锁定）。
public enum TranslationBackendError: Error, Sendable, Hashable, CaseIterable {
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

/// 翻译后端缝隙：Provider 只依赖本协议执行翻译；
/// 真实实现为 AppleTranslationBackend，测试实现为假后端。
public protocol TranslationBackend: Sendable {
    /// 非流式翻译：返回完整译文与可选检测源语言。
    /// 中断抛 `TranslationBackendError`（或由适配层映射后的结构化错误）。
    func translateNonStreaming(
        text: String, options: TranslationBackendOptions
    ) async throws -> TranslationBackendOutcome

    /// 流式翻译：逐帧经 `emit` 交付，返回后端报告的源语言；
    /// `emit` 抛错（组装违约/取消检查）时实现须传播，不得继续产出帧。
    /// 中断抛 `TranslationBackendError`；已产出部分帧后中断是否算数由
    /// Provider 依据组装状态收尾（有部分译文 → incomplete，零译文 → 失败通道）。
    func translateStreaming(
        text: String,
        options: TranslationBackendOptions,
        emit: @escaping @Sendable (TranslationBackendFrame) async throws -> Void
    ) async throws -> String?
}
