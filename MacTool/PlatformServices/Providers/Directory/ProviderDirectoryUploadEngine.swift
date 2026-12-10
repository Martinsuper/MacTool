//
// ProviderDirectoryUploadEngine.swift
// MacTool 插件平台 · PlatformServices 模块 · Providers/Directory（T55）
//
// 上传族远程引擎（T55-14..T55-17）：共用骨架发送，复用 T53
// 协调器的终态与失败口径：
// - 执行前校验（零发送于拒绝时）：历史去重键经契约
//   `UploadHistoryHint` 校验；配置 `accountRef`（若配置）须与请求
//   一致；载荷字节数/SHA-256 须与请求期望一致（T53 本体口径）；
//   目的地策略仍先于凭据取用（引擎骨架保证零取用零发送）；
// - 请求最小形态（全族冻结）：PUT 端点基址 + 百分号编码对象键
//   路径，正文为载荷字节，头含 `Content-Type`（缺省
//   `application/octet-stream`）与 `X-Content-Sha256`（引擎在凭据
//   闭包外计算的载荷摘要，非秘密）。四家共用 SigV4 族样式：签名
//   派生只在凭据受限闭包内完成（见远程引擎），原始秘密不进入头值；
// - 终态复用 T53 口径：2xx → 合成成功终态 `committed`（对象标识
//   取响应 JSON `objectID` → 响应头版本标识/ETag → 桶/对象键兜底；
//   访问 URL 取响应 `accessURL`（须 https）或基址拼接，基址非
//   https 时为 nil；SHA-256 取响应值或载荷摘要）；正文为非空
//   畸形 JSON → `businessFailure/never`（details
//   `malformedResponse`）；含糊传输失败（连接丢失/期限/派发后
//   取消/提供者超时，含传输抛出的 `CancellationError`）→ 契约
//   未知终态（`unknown` + `never` + 禁止自动重放，由 DTO 强制）；
//   4xx → `businessFailure/never`（明确拒绝不合成未知终态）；
//   5xx → `dependencyUnavailable`；其余状态同归 4xx 口径；
//   派发前确定失败 → `dependencyUnavailable`。任何路径传输至多
//   调用一次，绝不自动重试、绝不自动重放；
// - 历史记账仍归 T53 统一协调器所有者：本提供方不自行记账
//   （成功响应携带去重键提示，宿主据此恰记一次），与协调器分工
//   一致。错误文本不含秘密、凭据引用原文与载荷内容。
//
// 模块边界：本文件只允许 import PluginSDK 与 Foundation。
//

import Foundation
import PluginSDK

/// 上传扩展提供方：绑定目录定义 + 远程配置 + 引擎。
/// 载荷与历史去重键经调用参数透传（与 T53 协调器
/// `execute(request:payload:historyDedupeKey:)` 同口径）。
public struct ProviderDirectoryUploadProvider {
    /// 本提供方定义（族必须为上传，构造时校验）。
    public let definition: ProviderDirectoryDefinition
    /// 远程配置（端点覆盖、凭据绑定、账户引用）。
    public let configuration: ProviderDirectoryRemoteConfiguration
    private let executor: ProviderDirectoryRemoteExecutor

    public init(
        definition: ProviderDirectoryDefinition,
        configuration: ProviderDirectoryRemoteConfiguration,
        executor: ProviderDirectoryRemoteExecutor
    ) throws {
        guard definition.family == .upload else {
            throw PluginError.invalidState("上传提供方定义族不符")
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
            throw PluginError.invalidState("上传提供方不在扩展目录中")
        }
        try self.init(definition: definition, configuration: configuration, executor: executor)
    }

    /// 执行一次上传：发送前全量校验，至多发送一次，按 T53 口径
    /// 返回成功/未知终态或抛结构化错误。
    /// - Parameters:
    ///   - request: 冻结契约请求（构造时已校验对象键/账户引用等）。
    ///   - payload: 待上传正文（须与请求期望字节数/摘要一致）。
    ///   - historyDedupeKey: 历史去重键（经契约校验，非法时零发送）。
    ///   - context: 可选操作上下文；派发前已取消抛 `cancelled`，
    ///     派发后取消由传输以含糊失败进入未知终态。
    public func execute(
        request: UploadRequest,
        payload: Data,
        historyDedupeKey: String,
        context: (any OperationContext)? = nil
    ) async throws -> UploadObjectOutcome {
        if let context { try context.checkCancellation() }

        // 1. 历史去重键与账户引用、载荷一致性先行校验（零发送）。
        let historyHint = try UploadHistoryHint(dedupeKey: historyDedupeKey)
        if let configuredRef = configuration.accountRef,
            configuredRef != request.accountRef {
            throw PluginError.permissionDenied("上传账户引用与提供者配置不匹配")
        }
        if let expected = request.byteLength, expected != Int64(payload.count) {
            throw PluginError.invalidState("上传载荷字节数与请求预期不一致")
        }
        let payloadSHA256 = ProviderDirectoryRemoteExecutor.sha256Hex(payload)
        if let expectedSHA256 = request.sha256, expectedSHA256 != payloadSHA256 {
            throw PluginError.invalidState("上传载荷摘要与请求预期不一致")
        }

        // 2. 组装 PUT 请求（对象键路径百分号编码，头含内容摘要）。
        let objectPath = ProviderDirectoryRemoteExecutor.percentEncodedObjectKeyPath(request.objectKey)
        let urlString = executor.resolvedURLString(
            definition: definition, configuration: configuration,
            additionalPath: objectPath)
        let headers = [
            ProviderDirectoryHTTPHeaderField(
                name: "Content-Type", value: request.mimeType ?? "application/octet-stream"),
            ProviderDirectoryHTTPHeaderField(name: "X-Content-Sha256", value: payloadSHA256)
        ]

        // 3. 发送恰一次；含糊失败与取消进入未知终态（T53 口径）。
        let response: ProviderDirectoryHTTPResponse
        do {
            response = try await executor.sendOnce(
                definition: definition, configuration: configuration,
                urlString: urlString, headers: headers, body: payload)
        } catch let error as PluginError {
            throw error
        } catch is CancellationError {
            return try Self.unknownOutcome(
                objectKey: request.objectKey, reason: .cancelledAfterDispatch)
        } catch let failure as ProviderDirectoryTransportFailure {
            if let ambiguous = failure.ambiguousFailure {
                return try Self.unknownOutcome(
                    objectKey: request.objectKey, reason: ambiguous.unknownReason)
            }
            throw PluginError.dependencyUnavailable("上传传输在派发前失败")
        }

        // 4. 按状态码收敛（与 T53 协调器逐项同口径）。
        switch response.statusCode {
        case 200...299:
            return try Self.successOutcome(
                definition: definition,
                configuration: configuration,
                request: request,
                payloadSHA256: payloadSHA256,
                urlString: urlString,
                response: response,
                historyHint: historyHint)
        case 400...499:
            throw PluginError.businessFailure(
                "上传被远端明确拒绝（状态码 \(response.statusCode)）",
                retry: .never,
                details: Self.statusDetails(response.statusCode, token: "http_client_error"))
        case 500...599:
            throw PluginError.dependencyUnavailable(
                "上传服务暂时不可用（状态码 \(response.statusCode)）",
                details: Self.statusDetails(response.statusCode, token: "http_server_error"))
        default:
            throw PluginError.businessFailure(
                "上传收到未预期状态码（\(response.statusCode)）",
                retry: .never,
                details: Self.statusDetails(response.statusCode, token: "http_unexpected_status"))
        }
    }

    // MARK: - 终态合成（复用 T53 协调器对象标识优先级）

    private static func successOutcome(
        definition: ProviderDirectoryDefinition,
        configuration: ProviderDirectoryRemoteConfiguration,
        request: UploadRequest,
        payloadSHA256: String,
        urlString: String,
        response: ProviderDirectoryHTTPResponse,
        historyHint: UploadHistoryHint
    ) throws -> UploadObjectOutcome {
        let normalizedHeaders = Dictionary(
            response.headers.map { ($0.key.lowercased(), $0.value) },
            uniquingKeysWith: { first, _ in first })

        // 正文：空 → 纯头/兜底合成；JSON 对象 → 取冻结键；非空畸形 → 拒绝。
        var bodyObject: JSONValue?
        if !response.body.isEmpty {
            do {
                bodyObject = try StrictJSON.parse(response.body)
            } catch {
                throw malformed()
            }
            guard let bodyObject, case .object = bodyObject else {
                throw malformed()
            }
        }

        // 对象标识优先级（T53）：响应字段 → 版本头 → 桶/对象键兜底。
        let headerObjectID = normalizedHeaders["x-amz-version-id"]
            ?? normalizedHeaders["x-oss-version-id"]
            ?? normalizedHeaders["x-cos-version-id"]
            ?? normalizedHeaders["etag"]
        let bodyObjectID = bodyObject.flatMap { uploadString($0[definition.responseTextKey]) }
            ?? bodyObject.flatMap { uploadString($0["id"]) }
            ?? bodyObject.flatMap { uploadString($0["objectId"]) }
        let bucketFallback = bucketSegment(of: urlString, definition: definition, configuration: configuration)
        let objectID = bodyObjectID ?? headerObjectID ?? "\(bucketFallback)/\(request.objectKey)"

        // 访问 URL：响应字段（https 才采信）→ 拼接基址（https 才回填）。
        let bodyAccessURL = bodyObject.flatMap { uploadString($0["accessURL"]) }
            ?? bodyObject.flatMap { uploadString($0["url"]) }
        let accessURL: String?
        if let bodyAccessURL, bodyAccessURL.hasPrefix("https://") {
            accessURL = bodyAccessURL
        } else if urlString.hasPrefix("https://") {
            accessURL = urlString
        } else {
            accessURL = nil
        }

        let sha256 = bodyObject.flatMap { uploadString($0["sha256"]) } ?? payloadSHA256
        do {
            let success = try UploadSuccessResponse(
                objectKey: request.objectKey,
                objectID: objectID,
                accessURL: accessURL,
                sha256: sha256,
                historyHint: historyHint)
            return .succeeded(success)
        } catch {
            // 响应字段不合契约（标识含控制字符/摘要形态非法等）结构化拒绝。
            throw PluginError.invalidState(
                "上传成功响应不符合契约",
                details: .object(["error": .string("invalidResponse")]))
        }
    }

    /// 未知终态合成（DTO 强制 unknown + never + 禁止重放）。
    private static func unknownOutcome(
        objectKey: String, reason: UploadUnknownReason
    ) throws -> UploadObjectOutcome {
        let unknown = try UploadUnknownResponse(
            objectKey: objectKey,
            remoteObjectIDIfKnown: nil,
            unknownReason: reason)
        return .unknown(unknown)
    }

    /// 桶兜底段：端点基址（覆盖优先）的末路径段；无路径时用主机。
    private static func bucketSegment(
        of urlString: String,
        definition: ProviderDirectoryDefinition,
        configuration: ProviderDirectoryRemoteConfiguration
    ) -> String {
        let base = configuration.endpointOverride ?? definition.defaultEndpoint
        if let host = URL(string: base)?.host, host.isEmpty == false,
            let last = URL(string: base)?.pathComponents.last(where: { $0 != "/" }),
            last != "/" {
            return last
        }
        return URL(string: base)?.host ?? "bucket"
    }

    static func statusDetails(_ statusCode: Int, token: String) -> JSONValue {
        .object([
            "error": .string(token),
            "statusCode": .number(.int(Int64(statusCode)))
        ])
    }

    static func malformed() -> PluginError {
        PluginError.businessFailure(
            "上传成功响应不符合契约", retry: .never,
            details: .object(["error": .string("malformedResponse")]))
    }
}

// MARK: - 最小形态读取辅助（文件内）

private func uploadString(_ value: JSONValue?) -> String? {
    guard let value, case .string(let text) = value else { return nil }
    return text
}
