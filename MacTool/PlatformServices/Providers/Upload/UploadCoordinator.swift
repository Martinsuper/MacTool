//
// UploadCoordinator.swift
// MacTool 插件平台 · PlatformServices 模块 · Providers/Upload（T53）
//
// 上传协调器：固定单次发送语义（任何结果下传输调用恰一次，绝不自动
// 重试、绝不自动重放）：
// - 成功（2xx）：合成冻结契约成功终态（`committed`），对象标识取传输
//   回执字段或响应版本头；历史记账经注入缝隙恰一次，记账失败不推翻
//   已提交成功，只在结果中标注为 `recordingFailed`；
// - 含糊失败（发送后连接丢失/期限/取消/提供者超时）：返回契约未知
//   终态（`unknown` + `retryAdvice = .never` + 禁止自动重放，DTO 强制）；
// - 明确拒绝（4xx）：抛结构化业务失败，不合成未知终态；服务端错误
//   （5xx）映射结构化不可用错误；其余状态码同归业务失败；
// - 目的地策略拒绝、凭据不匹配/已撤销均在签名与发送之前拒绝
//   （传输零调用）；全部错误文本不含秘密值。
//
// 传输与历史均为注入缝隙；真实网络传输由宿主装配层后续以 T26 网络
// 后端适配，本波次不实现。模块边界：只 import PluginSDK 与 Foundation。
//

import Foundation
import PluginSDK

// MARK: - 传输缝隙

/// 传输回执：只携带可安全输出的事实（状态码、响应头、对象标识）。
public struct UploadTransportResponse: Sendable, Equatable {
    /// HTTP 状态码。
    public let statusCode: Int
    /// 响应头（大小写不敏感地由协调器读取版本头）。
    public let headers: [String: String]
    /// 传输回执的对象标识（后端已知时提供）。
    public let objectIDIfKnown: String?

    public init(
        statusCode: Int,
        headers: [String: String] = [:],
        objectIDIfKnown: String? = nil
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.objectIDIfKnown = objectIDIfKnown
    }
}

/// 发送后结果含糊的失败：远端可能已受理，禁止自动重放。
public enum UploadAmbiguousFailure: Error, Sendable, Equatable {
    /// 连接在远端受理后丢失。
    case connectionLost
    /// 操作期限到达时远端结果无法确定。
    case deadlineExceeded
    /// 已派发后收到取消。
    case cancelledAfterDispatch
    /// 提供者超时且未返回可确认结果。
    case providerTimeout

    /// 对应冻结契约的未知原因。
    public var unknownReason: UploadUnknownReason {
        switch self {
        case .connectionLost: return .connectionLost
        case .deadlineExceeded: return .deadlineExceeded
        case .cancelledAfterDispatch: return .cancelledAfterDispatch
        case .providerTimeout: return .providerTimeout
        }
    }
}

/// 上传传输协议：接收已签名请求值类型并恰发送一次。实现约定：明确
/// 结果以状态码回执表达；发送后含糊失败必须抛 `UploadAmbiguousFailure`
/// （任务取消抛 `CancellationError`），不得自行重试。
public protocol UploadTransport: Sendable {
    func send(_ request: SignedUploadHTTPRequest) async throws -> UploadTransportResponse
}

// MARK: - 历史缝隙

/// 上传历史记账缝隙：成功后恰调用一次；实现失败只影响记账标注，
/// 不得改变已提交的远端结果。
public protocol UploadHistoryRecording: Sendable {
    func record(_ response: UploadSuccessResponse) async throws
}

// MARK: - 执行结果

/// 协调器执行结果：终态为契约成功/未知联合；成功时另标注记账状态。
public struct UploadExecutionResult: Sendable, Equatable {
    /// 历史记账状态：仅成功终态携带。
    public enum HistoryRecordingState: Sendable, Equatable {
        /// 历史已记录（恰一次）。
        case recorded
        /// 历史记账失败（远端成功不因此改判）。
        case recordingFailed
    }

    /// 契约终态（成功或结果未知）。
    public let outcome: UploadObjectOutcome
    /// 历史记账状态；未知终态为 nil。
    public let historyRecording: HistoryRecordingState?

    public init(
        outcome: UploadObjectOutcome,
        historyRecording: HistoryRecordingState? = nil
    ) {
        self.outcome = outcome
        self.historyRecording = historyRecording
    }

    /// 成功响应（未知终态为 nil）。
    public var successResponse: UploadSuccessResponse? {
        if case .succeeded(let response) = outcome { return response }
        return nil
    }

    /// 未知响应（成功终态为 nil）。
    public var unknownResponse: UploadUnknownResponse? {
        if case .unknown(let response) = outcome { return response }
        return nil
    }
}

// MARK: - 协调器

/// 上传协调器：装配目的地策略、凭据库、签名提供者、传输与历史。
public final class UploadCoordinator: @unchecked Sendable {
    private let signer: any UploadRequestSigning
    private let destinationPolicy: NetworkDestinationPolicy
    private let credentialVault: any CredentialVaultProtocol
    private let transport: any UploadTransport
    private let historyRecorder: any UploadHistoryRecording
    private let now: @Sendable () -> Date

    public init(
        signer: any UploadRequestSigning,
        destinationPolicy: NetworkDestinationPolicy,
        credentialVault: any CredentialVaultProtocol,
        transport: any UploadTransport,
        historyRecorder: any UploadHistoryRecording,
        now: @escaping @Sendable () -> Date
    ) {
        self.signer = signer
        self.destinationPolicy = destinationPolicy
        self.credentialVault = credentialVault
        self.transport = transport
        self.historyRecorder = historyRecorder
        self.now = now
    }

    /// 执行一次上传：任何路径下传输至多调用一次（恰一次、零次仅当
    /// 前置校验拒绝）。签名日期由注入时钟决定。
    ///
    /// - Parameters:
    ///   - request: 冻结契约请求（构造时已校验对象键/账户引用等）。
    ///   - payload: 待上传正文（须与请求期望字节数/摘要一致）。
    ///   - historyDedupeKey: 历史去重键（经契约 `UploadHistoryHint`
    ///     校验；非法时在发送前拒绝）。
    public func execute(
        request: UploadRequest,
        payload: Data,
        historyDedupeKey: String,
        queryItems: [AmazonS3QueryItem] = []
    ) async throws -> UploadExecutionResult {
        // 1. 历史去重键先经契约校验，非法时零发送。
        let historyHint = try UploadHistoryHint(dedupeKey: historyDedupeKey)

        // 2. 账户引用必须与提供者配置一致，否则按凭据隔离拒绝。
        let configuration = signer.configuration
        guard configuration.accountRef == request.accountRef else {
            throw PluginError.permissionDenied("上传账户引用与提供者配置不匹配")
        }

        // 3. 规范请求（纯逻辑）：载荷字节数/摘要与 DTO 期望不一致时拒绝。
        let canonical = try signer.makeCanonicalRequest(
            request: request, payload: payload, now: now(), queryItems: queryItems)

        // 4. 目的地策略复核（https + 名单主机）：拒绝时不签名、不发送。
        _ = try destinationPolicy.validate(canonical.urlString)

        // 5. 凭据受限取用（按插件+账户精确绑定）：不匹配/已撤销拒绝且零发送。
        let credential = try credentialVault.resolve(
            configuration.credentialReference,
            plugin: configuration.pluginID,
            account: configuration.accountID
        )

        // 6. 签名（秘密只在凭据闭包内派生）后发送恰一次。
        let signed = signer.sign(canonical: canonical, credential: credential)
        let response: UploadTransportResponse
        do {
            response = try await transport.send(signed)
        } catch let failure as UploadAmbiguousFailure {
            return try unknownResult(
                objectKey: request.objectKey, reason: failure.unknownReason)
        } catch is CancellationError {
            return try unknownResult(
                objectKey: request.objectKey, reason: .cancelledAfterDispatch)
        }

        // 7. 按状态码收敛终态；无任何分支重试或重放。
        switch response.statusCode {
        case 200...299:
            return try await successResult(
                request: request,
                canonical: canonical,
                response: response,
                historyHint: historyHint
            )
        case 400...499:
            throw PluginError.businessFailure(
                "上传被远端明确拒绝（状态码 \(response.statusCode)）",
                retry: .never
            )
        case 500...599:
            throw PluginError.dependencyUnavailable(
                "上传服务暂时不可用（状态码 \(response.statusCode)）"
            )
        default:
            throw PluginError.businessFailure(
                "上传收到未预期状态码（\(response.statusCode)）",
                retry: .never
            )
        }
    }

    // MARK: 终态合成

    private func successResult(
        request: UploadRequest,
        canonical: AmazonS3CanonicalRequest,
        response: UploadTransportResponse,
        historyHint: UploadHistoryHint
    ) async throws -> UploadExecutionResult {
        let normalizedHeaders = Dictionary(
            response.headers.map { ($0.key.lowercased(), $0.value) },
            uniquingKeysWith: { first, _ in first }
        )
        // 对象标识优先级：传输回执字段 → 响应版本头 → 桶/对象键兜底。
        let objectID = response.objectIDIfKnown
            ?? normalizedHeaders["x-amz-version-id"]
            ?? "\(canonical.bucket)/\(canonical.objectKey)"
        let success = try UploadSuccessResponse(
            objectKey: request.objectKey,
            objectID: objectID,
            accessURL: canonical.accessURLString,
            sha256: canonical.payloadSHA256,
            historyHint: historyHint
        )

        // 历史记账恰一次；失败只标注、不改判已提交成功。
        let historyState: UploadExecutionResult.HistoryRecordingState
        do {
            try await historyRecorder.record(success)
            historyState = .recorded
        } catch {
            historyState = .recordingFailed
        }
        return UploadExecutionResult(
            outcome: .succeeded(success),
            historyRecording: historyState
        )
    }

    private func unknownResult(
        objectKey: String,
        reason: UploadUnknownReason
    ) throws -> UploadExecutionResult {
        // DTO 强制：unknown + never + 禁止自动重放。
        let unknown = try UploadUnknownResponse(
            objectKey: objectKey,
            remoteObjectIDIfKnown: nil,
            unknownReason: reason
        )
        return UploadExecutionResult(outcome: .unknown(unknown))
    }
}
