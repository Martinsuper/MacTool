//
// ProviderDirectoryUploadDefinitions.swift
// MacTool 插件平台 · PlatformServices 模块 · Providers/Directory（T55）
//
// 上传族扩展定义（T55-14..T55-17，共 4 条）：目录事实字段自冻结
// 目录条目复制，本文件只冻结映射策略。四家均为对象存储 PUT：
// - 阿里云 OSS（T55-14）：SigV4 族（OSS4 原生签名替换点预留）；
// - 腾讯云 COS（T55-15）：SigV4 族（TC3 原生签名替换点预留）；
// - 七牛 Kodo（T55-16）：SigV4 族（QiniuSign 原生签名替换点预留）；
// - Cloudflare R2（T55-17）：SigV4 族（S3 兼容签名）。
// 请求最小形态（全族冻结）：PUT，URL 为端点基址（含桶路径）追加
// 百分号编码对象键，正文为载荷字节，头含 `Content-Type` 与
// `X-Content-Sha256`；响应最小形态为
// `{"objectID": ..., "accessURL": ..., "sha256": ...}`，空正文时按
// T53 协调器口径以响应头/桶键兜底合成成功终态（见上传引擎文件）。
// 四家原生签名算法差异不在本波次：引擎仅在凭据受限闭包内派生
// SigV4 族 Authorization 形态，真实签名替换点即认证样式枚举。
//
// 模块边界：本文件只允许 import PluginSDK 与 Foundation。
//
// swiftlint:disable force_try
// 理由：目录定义条目均为自冻结目录逐字复制的字面量，构建校验覆盖构造结果。

import Foundation
import PluginSDK

/// 上传族扩展定义表（T55-14..T55-17）。
public enum ProviderDirectoryUploadDefinitions {
    /// 构造一条上传定义：目录字段自冻结条目复制，策略字段由本文件冻结。
    private static func makeDefinition(
        providerRawValue: String,
        requestMappingID: String,
        responseMappingID: String
    ) throws -> ProviderDirectoryDefinition {
        let providerID = try ProviderID(providerRawValue)
        guard let entry = FrozenServiceProviderList.frozen.entry(providerID: providerID) else {
            throw ProviderDirectoryError.missingCatalogEntry(providerRawValue)
        }
        return ProviderDirectoryDefinition(
            providerID: entry.providerID,
            family: .upload,
            contractID: entry.contractID,
            deliveryTaskID: entry.deliveryTaskID,
            isLocalFirst: entry.isLocalFirst,
            defaultEndpoint: entry.testAccountFixtureGuide.fakeEndpoint,
            authStyle: .signatureV4Family,
            authHeaderName: "Authorization",
            authQueryName: nil,
            httpMethod: "PUT",
            endpointPathSuffix: "",
            requestMappingID: requestMappingID,
            responseMappingID: responseMappingID,
            responseLinesKey: "",
            responseTextKey: "objectID"
        )
    }

    /// 四条定义（顺序即任务编号序；目录构建后按 ProviderID 排序）。
    public static let definitions: [ProviderDirectoryDefinition] = try! makeDefinitions()

    private static func makeDefinitions() throws -> [ProviderDirectoryDefinition] {
        try [
        // T55-14 阿里云 OSS 上传：SigV4 族。
        try makeDefinition(
            providerRawValue: "mactool.provider.upload.aliyun-oss",
            requestMappingID: "upload.aliyunOss.request.v1",
            responseMappingID: "upload.aliyunOss.response.v1"),
        // T55-15 腾讯云 COS 上传：SigV4 族。
        try makeDefinition(
            providerRawValue: "mactool.provider.upload.tencent-cos",
            requestMappingID: "upload.tencentCos.request.v1",
            responseMappingID: "upload.tencentCos.response.v1"),
        // T55-16 七牛 Kodo 上传：SigV4 族。
        try makeDefinition(
            providerRawValue: "mactool.provider.upload.qiniu-kodo",
            requestMappingID: "upload.qiniuKodo.request.v1",
            responseMappingID: "upload.qiniuKodo.response.v1"),
        // T55-17 Cloudflare R2 上传：SigV4 族（S3 兼容）。
        try makeDefinition(
            providerRawValue: "mactool.provider.upload.cloudflare-r2",
            requestMappingID: "upload.cloudflareR2.request.v1",
            responseMappingID: "upload.cloudflareR2.response.v1")
        ]
    }
}

// swiftlint:enable force_try
