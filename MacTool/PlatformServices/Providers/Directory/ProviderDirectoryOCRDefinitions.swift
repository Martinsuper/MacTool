//
// ProviderDirectoryOCRDefinitions.swift
// MacTool 插件平台 · PlatformServices 模块 · Providers/Directory（T55）
//
// OCR 族扩展定义（T55-01..T55-07，共 7 条）：目录事实字段（提供方
// ID、契约、本地优先、任务编号、缺省端点）一律自冻结目录条目复制，
// 本文件只冻结映射策略（认证样式、路径后缀、请求/响应映射标识）：
// - 百度（T55-01）：查询令牌 `access_token`；请求体最小形态
//   `{"image": <资源句柄原文>, "language_type": ..., "detect_direction": true}`；
// - 腾讯云（T55-02）：SigV4 族 `Authorization`（TC3 原生签名替换点
//   预留于样式枚举）；请求体 `{"image": ..., "action": "GeneralBasicOCR"}`；
// - Google Cloud Vision（T55-03）：头密钥 `x-goog-api-key`；请求体
//   `{"requests":[{"image":{"contentRef": ...}, "features":[{"type":"TEXT_DETECTION"}]}]}`；
// - Azure AI Vision（T55-04）：头密钥 `Ocp-Apim-Subscription-Key`；
//   请求体 `{"url": <资源句柄原文>, "language": ..., "detectOrientation": true}`；
// - OCR.space（T55-05）：头密钥 `apikey`；请求体
//   `{"base64Image": <资源句柄原文>, "scale": true, "OCREngine": "2"}`；
// - OpenAI 兼容视觉（T55-06）：Bearer；请求体 `messages` 嵌套形态；
// - Ollama 本地视觉（T55-07）：环回端点、无认证样式；请求体
//   `{"model": "llava", "stream": false, ...}`。
// 响应最小形态（全族冻结）：归一化左上原点行数组
// `{"lines": [{"text": ..., "x": ..., "y": ..., "width": ..., "height": ...,
// "confidence": ...}], "detectedLanguages": [...]}`，坐标换算复用
// T51 共享纯函数面（见 OCR 引擎文件）。各家真实响应形态差异预留于
// 各响应映射标识的替换点，不在本波次联调。
//
// 模块边界：本文件只允许 import PluginSDK 与 Foundation。
//
// swiftlint:disable force_try
// 理由：目录定义条目均为自冻结目录逐字复制的字面量，构建校验覆盖构造结果。

import Foundation
import PluginSDK

/// OCR 族扩展定义表（T55-01..T55-07）。
public enum ProviderDirectoryOCRDefinitions {
    /// 构造一条 OCR 定义：目录字段自冻结条目复制，策略字段由本文件冻结。
    private static func makeDefinition(
        providerRawValue: String,
        authStyle: ProviderDirectoryAuthStyle,
        authHeaderName: String?,
        authQueryName: String?,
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
            family: .ocr,
            contractID: entry.contractID,
            deliveryTaskID: entry.deliveryTaskID,
            isLocalFirst: entry.isLocalFirst,
            defaultEndpoint: entry.testAccountFixtureGuide.fakeEndpoint,
            authStyle: authStyle,
            authHeaderName: authHeaderName,
            authQueryName: authQueryName,
            httpMethod: "POST",
            endpointPathSuffix: endpointPathSuffix,
            requestMappingID: requestMappingID,
            responseMappingID: responseMappingID,
            responseLinesKey: "lines",
            responseTextKey: "text"
        )
    }

    /// 七条定义（顺序即任务编号序；目录构建后按 ProviderID 排序）。
    public static let definitions: [ProviderDirectoryDefinition] = try! makeDefinitions()

    private static func makeDefinitions() throws -> [ProviderDirectoryDefinition] {
        try [
        // T55-01 百度 OCR：查询令牌。
        try makeDefinition(
            providerRawValue: "mactool.provider.ocr.baidu",
            authStyle: .queryToken, authHeaderName: nil, authQueryName: "access_token",
            endpointPathSuffix: "/ocr",
            requestMappingID: "ocr.baidu.request.v1",
            responseMappingID: "ocr.baidu.response.v1"),
        // T55-02 腾讯云 OCR：SigV4 族（TC3 原生签名替换点）。
        try makeDefinition(
            providerRawValue: "mactool.provider.ocr.tencent",
            authStyle: .signatureV4Family, authHeaderName: "Authorization", authQueryName: nil,
            endpointPathSuffix: "/ocr",
            requestMappingID: "ocr.tencent.request.v1",
            responseMappingID: "ocr.tencent.response.v1"),
        // T55-03 Google Cloud Vision OCR：头密钥。
        try makeDefinition(
            providerRawValue: "mactool.provider.ocr.google-vision",
            authStyle: .headerAPIKey, authHeaderName: "x-goog-api-key", authQueryName: nil,
            endpointPathSuffix: "/images:annotate",
            requestMappingID: "ocr.googleVision.request.v1",
            responseMappingID: "ocr.googleVision.response.v1"),
        // T55-04 Azure AI Vision OCR：头密钥。
        try makeDefinition(
            providerRawValue: "mactool.provider.ocr.azure-vision",
            authStyle: .headerAPIKey, authHeaderName: "Ocp-Apim-Subscription-Key",
            authQueryName: nil,
            endpointPathSuffix: "/read/analyze",
            requestMappingID: "ocr.azureVision.request.v1",
            responseMappingID: "ocr.azureVision.response.v1"),
        // T55-05 OCR.space：头密钥。
        try makeDefinition(
            providerRawValue: "mactool.provider.ocr.ocrspace",
            authStyle: .headerAPIKey, authHeaderName: "apikey", authQueryName: nil,
            endpointPathSuffix: "/parse/image",
            requestMappingID: "ocr.ocrspace.request.v1",
            responseMappingID: "ocr.ocrspace.response.v1"),
        // T55-06 OpenAI 兼容视觉 OCR：Bearer。
        try makeDefinition(
            providerRawValue: "mactool.provider.ocr.openai-compatible",
            authStyle: .bearer, authHeaderName: "Authorization", authQueryName: nil,
            endpointPathSuffix: "/chat/completions",
            requestMappingID: "ocr.openaiCompatible.request.v1",
            responseMappingID: "ocr.openaiCompatible.response.v1"),
        // T55-07 Ollama 本地视觉 OCR：环回端点、无认证。
        try makeDefinition(
            providerRawValue: "mactool.provider.ocr.ollama",
            authStyle: .noneLocal, authHeaderName: nil, authQueryName: nil,
            endpointPathSuffix: "",
            requestMappingID: "ocr.ollama.request.v1",
            responseMappingID: "ocr.ollama.response.v1")
        ]
    }
}

// swiftlint:enable force_try
