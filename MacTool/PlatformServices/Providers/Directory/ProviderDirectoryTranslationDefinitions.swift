//
// ProviderDirectoryTranslationDefinitions.swift
// MacTool 插件平台 · PlatformServices 模块 · Providers/Directory（T55）
//
// 翻译族扩展定义（T55-08..T55-13，共 6 条）：目录事实字段自冻结
// 目录条目复制，本文件只冻结映射策略：
// - DeepL（T55-08）：头密钥 `DeepL-Auth-Key`；请求体
//   `{"text": [<源文本>], "target_lang": ..., "source_lang": ...}`；
// - DeepLX（T55-09）：Bearer（自托管实例可替换为无认证，替换点在
//   样式枚举）；请求体 `{"text": ..., "source_lang": ..., "target_lang": ...}`；
// - OpenAI（T55-10）：Bearer；请求体 `messages` 对话嵌套形态；
// - DeepSeek（T55-11）：Bearer；请求体 `messages` 对话嵌套形态；
// - Claude（T55-12）：头密钥 `x-api-key`；请求体 `messages` 嵌套形态；
// - 自定义端点（T55-13）：Bearer，用户自备端点经配置覆盖注入；
//   请求体为契约字段直映形态。
// 响应最小形态（全族冻结）：
// `{"translatedText": ..., "detectedSourceLanguage": ..., "finishReason": "stop"|"length"}`，
// 另容忍 DeepL 嵌套 `translations[0].text` 与对话形态
// `choices[0].message.content` 两种公开惯例嵌套；多帧形态
// `{"chunks": [{"seq": ..., "deltaText": ..., "isFinal": ...}]}` 时
// 复用 T52 组装口径（见翻译引擎文件）。
//
// 模块边界：本文件只允许 import PluginSDK 与 Foundation。
//
// swiftlint:disable force_try
// 理由：目录定义条目均为自冻结目录逐字复制的字面量，构建校验覆盖构造结果。

import Foundation
import PluginSDK

/// 翻译族扩展定义表（T55-08..T55-13）。
public enum ProviderDirectoryTranslationDefinitions {
    /// 构造一条翻译定义：目录字段自冻结条目复制，策略字段由本文件冻结。
    private static func makeDefinition(
        providerRawValue: String,
        authStyle: ProviderDirectoryAuthStyle,
        authHeaderName: String?,
        endpointPathSuffix: String,
        requestMappingID: String,
        responseMappingID: String
    ) throws -> ProviderDirectoryDefinition {
        let providerID = try ProviderID(providerRawValue)
        guard let entry = FrozenServiceProviderList.frozen.entry(providerID: providerID) else {
            throw ProviderDirectoryError.missingCatalogEntry(providerRawValue)
        }
        return ProviderDirectoryDefinition(
            providerID: entry.providerID,
            family: .translation,
            contractID: entry.contractID,
            deliveryTaskID: entry.deliveryTaskID,
            isLocalFirst: entry.isLocalFirst,
            defaultEndpoint: entry.testAccountFixtureGuide.fakeEndpoint,
            authStyle: authStyle,
            authHeaderName: authHeaderName,
            authQueryName: nil,
            httpMethod: "POST",
            endpointPathSuffix: endpointPathSuffix,
            requestMappingID: requestMappingID,
            responseMappingID: responseMappingID,
            responseLinesKey: "",
            responseTextKey: "translatedText"
        )
    }

    /// 六条定义（顺序即任务编号序；目录构建后按 ProviderID 排序）。
    public static let definitions: [ProviderDirectoryDefinition] = try! makeDefinitions()

    private static func makeDefinitions() throws -> [ProviderDirectoryDefinition] {
        try [
        // T55-08 DeepL 翻译：头密钥。
        try makeDefinition(
            providerRawValue: "mactool.provider.translation.deepl",
            authStyle: .headerAPIKey, authHeaderName: "DeepL-Auth-Key",
            endpointPathSuffix: "/translate",
            requestMappingID: "translation.deepl.request.v1",
            responseMappingID: "translation.deepl.response.v1"),
        // T55-09 DeepLX 翻译：Bearer。
        try makeDefinition(
            providerRawValue: "mactool.provider.translation.deeplx",
            authStyle: .bearer, authHeaderName: "Authorization",
            endpointPathSuffix: "",
            requestMappingID: "translation.deeplx.request.v1",
            responseMappingID: "translation.deeplx.response.v1"),
        // T55-10 OpenAI 翻译：Bearer。
        try makeDefinition(
            providerRawValue: "mactool.provider.translation.openai",
            authStyle: .bearer, authHeaderName: "Authorization",
            endpointPathSuffix: "/chat/completions",
            requestMappingID: "translation.openai.request.v1",
            responseMappingID: "translation.openai.response.v1"),
        // T55-11 DeepSeek 翻译：Bearer。
        try makeDefinition(
            providerRawValue: "mactool.provider.translation.deepseek",
            authStyle: .bearer, authHeaderName: "Authorization",
            endpointPathSuffix: "/chat/completions",
            requestMappingID: "translation.deepseek.request.v1",
            responseMappingID: "translation.deepseek.response.v1"),
        // T55-12 Claude 翻译：头密钥。
        try makeDefinition(
            providerRawValue: "mactool.provider.translation.claude",
            authStyle: .headerAPIKey, authHeaderName: "x-api-key",
            endpointPathSuffix: "/messages",
            requestMappingID: "translation.claude.request.v1",
            responseMappingID: "translation.claude.response.v1"),
        // T55-13 自定义翻译端点：Bearer（端点经配置覆盖）。
        try makeDefinition(
            providerRawValue: "mactool.provider.translation.custom",
            authStyle: .bearer, authHeaderName: "Authorization",
            endpointPathSuffix: "/translate",
            requestMappingID: "translation.custom.request.v1",
            responseMappingID: "translation.custom.response.v1")
        ]
    }
}

// swiftlint:enable force_try
