//
// ProviderDirectoryRemoteEngine.swift
// MacTool 插件平台 · PlatformServices 模块 · Providers/Directory（T55）
//
// 通用远程执行引擎骨架（三族共用，族内映射分离见三族引擎文件）：
// - 传输缝隙：注入 `ProviderDirectoryHTTPTransport`（方法/URL/头/
//   正文 → 状态码/头/正文）；含糊失败子类经
//   `ProviderDirectoryTransportFailure` 区分（连接丢失/期限/派发后
//   取消/提供者超时/派发前确定失败）。测试假实现按提供方录制请求
//   并回放罐头响应，绝不发起真实连接；
// - 目的地先行：每次发送先经 `NetworkDestinationPolicy.validate`
//   （https / 环回 http、主机名单精确匹配）——策略拒绝时凭据不取用、
//   传输零调用，与 T53 协调器「策略拒绝零签名零发送」同口径；
// - 认证注入：按定义认证样式经同模块凭据库受限闭包
//   `CredentialUse.withSecret` 恰取用一次（无认证本地零取用）：
//   头密钥/Bearer 秘密只进入指定请求头，查询令牌秘密只进入指定
//   查询项，SigV4 族秘密只在闭包内派生签名；秘密不进入请求对象
//   之外的输出、日志形态（`description` 只含方法/主机/路径）与
//   错误文本；
// - 签名派生（SigV4 族本波次最小形态）：闭包内以 SHA-256 对
//   `秘密|方法|URL(不含查询)|正文摘要` 求摘要后填入
//   `AWS4-HMAC-SHA256 Credential=<访问密钥标识>/provider-directory, Signature=<摘要>`。
//   这不是任何厂商的可互通原生签名（OSS/COS/七牛/R2 差异见定义
//   文件诚实边界），替换点即认证样式枚举；访问密钥标识为非秘密
//   配置（配置 `accessKeyID`），缺省用 `provider-directory`。
// - 状态码与传输失败的族内分类映射不在本文件：骨架只负责恰一次
//   发送（绝不重试），分类令牌由三族引擎按 T51/T52/T53 口径冻结。
//
// 模块边界：本文件只允许 import PluginSDK、Foundation 与签名用
// CryptoKit（T23/T53 先例）。
//

import CryptoKit
import Foundation
import PluginSDK

// MARK: - 传输缝隙

/// 引擎请求头字段（保持插入顺序；测试按名查找）。
public struct ProviderDirectoryHTTPHeaderField: Sendable, Equatable, Hashable {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// 引擎 HTTP 请求：交给注入传输恰发送一次。头值可能含认证秘密，
/// 故 `description` 只输出方法/主机/路径（不含查询、不含头值、不含
/// 正文），防止经描述泄漏；录制断言应只在认证注入点核对头值。
public struct ProviderDirectoryHTTPRequest: Sendable, Equatable, CustomStringConvertible {
    public let method: String
    /// 完整 URL（含查询令牌样式下注入的查询项；校验在发送前完成）。
    public let urlString: String
    public let headers: [ProviderDirectoryHTTPHeaderField]
    public let body: Data
    /// 本次发送的提供方（假传输按提供方录制/分派）。
    public let providerID: ProviderID

    public init(
        method: String,
        urlString: String,
        headers: [ProviderDirectoryHTTPHeaderField],
        body: Data,
        providerID: ProviderID
    ) {
        self.method = method
        self.urlString = urlString
        self.headers = headers
        self.body = body
        self.providerID = providerID
    }

    /// 主机（小写原文，供测试按提供方核对，不输出查询）。
    public var host: String {
        URL(string: urlString)?.host ?? ""
    }

    /// 路径（不含查询；查询可能含令牌，故不进入描述）。
    public var path: String {
        URL(string: urlString)?.path ?? ""
    }

    public var description: String {
        "ProviderDirectoryHTTPRequest(\(method) \(host)\(path), "
            + "headers=\(headers.count), bodyBytes=\(body.count))"
    }
}

/// 引擎 HTTP 响应：状态码、响应头与正文（罐头回放面）。
public struct ProviderDirectoryHTTPResponse: Sendable, Equatable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }
}

/// 传输失败分类：前四类为「含糊失败」（远端可能已受理，与
/// `UploadAmbiguousFailure` 一一对应）；`definiteFailure` 为派发前
/// 确定失败（远端确定未受理）。实现约定：任务取消抛
/// `CancellationError`，不得携带可能含秘密/正文的原始描述。
public enum ProviderDirectoryTransportFailure: Error, Sendable, Equatable, CaseIterable {
    /// 连接在远端受理后丢失。
    case connectionLost
    /// 操作期限到达时远端结果无法确定。
    case deadlineExceeded
    /// 已派发后收到取消。
    case cancelledAfterDispatch
    /// 提供者超时且未返回可确认结果。
    case providerTimeout
    /// 派发前确定失败（例如连接拒绝，未发出请求）。
    case definiteFailure

    /// 对应的 T53 含糊失败（确定失败为 nil）。
    public var ambiguousFailure: UploadAmbiguousFailure? {
        switch self {
        case .connectionLost: return .connectionLost
        case .deadlineExceeded: return .deadlineExceeded
        case .cancelledAfterDispatch: return .cancelledAfterDispatch
        case .providerTimeout: return .providerTimeout
        case .definiteFailure: return nil
        }
    }
}

/// HTTP 传输缝隙：接收已组装请求恰发送一次，不得自行重试或重放。
public protocol ProviderDirectoryHTTPTransport: Sendable {
    func send(_ request: ProviderDirectoryHTTPRequest) async throws -> ProviderDirectoryHTTPResponse
}

// MARK: - 远程配置

/// 远程执行配置：端点覆盖与凭据绑定（均为非秘密；秘密只经凭据库）。
public struct ProviderDirectoryRemoteConfiguration: Sendable, Equatable {
    /// 账户端点覆盖；nil 表示用定义缺省端点（目录假端点占位）。
    /// 覆盖值仍须过目的地策略（https / 环回 http、主机名单）。
    public let endpointOverride: String?
    /// 凭据引用（查表令牌，非秘密本身）；无认证样式可为 nil。
    public let credentialReference: CredentialReference?
    /// 凭据归属插件（宿主权威身份）。
    public let pluginID: PluginID?
    /// 凭据归属账户。
    public let accountID: PluginAccountID?
    /// 访问密钥标识（非秘密，可进入 SigV4 Authorization 的 Credential 段）。
    public let accessKeyID: String?
    /// 账户配置引用（上传族要求与请求 `accountRef` 一致；其余族不校验）。
    public let accountRef: String?

    public init(
        endpointOverride: String? = nil,
        credentialReference: CredentialReference? = nil,
        pluginID: PluginID? = nil,
        accountID: PluginAccountID? = nil,
        accessKeyID: String? = nil,
        accountRef: String? = nil
    ) {
        self.endpointOverride = endpointOverride
        self.credentialReference = credentialReference
        self.pluginID = pluginID
        self.accountID = accountID
        self.accessKeyID = accessKeyID
        self.accountRef = accountRef
    }
}

// MARK: - 引擎

/// 通用远程执行引擎：目的地校验 → 凭据受限注入 → 恰一次传输。
/// 状态码收敛与失败分类由三族引擎承担（口径各异），本骨架不重试。
public struct ProviderDirectoryRemoteExecutor: Sendable {
    private let transport: any ProviderDirectoryHTTPTransport
    private let credentialVault: any CredentialVaultProtocol
    private let destinationPolicy: NetworkDestinationPolicy

    public init(
        transport: any ProviderDirectoryHTTPTransport,
        credentialVault: any CredentialVaultProtocol,
        destinationPolicy: NetworkDestinationPolicy
    ) {
        self.transport = transport
        self.credentialVault = credentialVault
        self.destinationPolicy = destinationPolicy
    }

    /// 解析请求 URL：基址取配置覆盖或定义缺省端点，依次追加定义路径
    /// 后缀与族内附加路径（上传族的对象键路径）。基址尾随 `/` 去除，
    /// 后缀按定义保证空串或以 `/` 开头。
    public func resolvedURLString(
        definition: ProviderDirectoryDefinition,
        configuration: ProviderDirectoryRemoteConfiguration,
        additionalPath: String = ""
    ) -> String {
        let base = configuration.endpointOverride ?? definition.defaultEndpoint
        var result = base
        while result.hasSuffix("/") { result = String(result.dropLast()) }
        result += definition.endpointPathSuffix
        result += additionalPath
        return result
    }

    /// 发送一次：策略校验（零取用零发送于拒绝时）→ 认证注入
    /// （恰一次取用；无认证零取用）→ 传输恰一次。传输抛错原样上抛
    /// 由族内引擎分类；本函数不吞错、不重试、不重放。
    public func sendOnce(
        definition: ProviderDirectoryDefinition,
        configuration: ProviderDirectoryRemoteConfiguration,
        urlString: String,
        headers: [ProviderDirectoryHTTPHeaderField],
        body: Data
    ) async throws -> ProviderDirectoryHTTPResponse {
        // 1. 目的地策略先行（https / 环回 http、主机名单精确匹配）。
        _ = try destinationPolicy.validate(urlString)

        // 2. 认证注入：秘密只存在于 withSecret 闭包内产生的请求头/查询。
        let (finalURLString, finalHeaders) = try Self.injectAuthentication(
            definition: definition,
            configuration: configuration,
            credentialVault: credentialVault,
            urlString: urlString,
            headers: headers,
            body: body
        )

        // 3. 恰一次传输。
        let request = ProviderDirectoryHTTPRequest(
            method: definition.httpMethod,
            urlString: finalURLString,
            headers: finalHeaders,
            body: body,
            providerID: definition.providerID
        )
        return try await transport.send(request)
    }

    /// 认证注入纯装配（同步）：需要凭据的样式恰调用一次
    /// `credentialVault.resolve`；策略/绑定失败在取用前以
    /// `permissionDenied` 拒绝（错误文本不含引用原文与秘密）。
    static func injectAuthentication(
        definition: ProviderDirectoryDefinition,
        configuration: ProviderDirectoryRemoteConfiguration,
        credentialVault: any CredentialVaultProtocol,
        urlString: String,
        headers: [ProviderDirectoryHTTPHeaderField],
        body: Data
    ) throws -> (urlString: String, headers: [ProviderDirectoryHTTPHeaderField]) {
        switch definition.authStyle {
        case .noneLocal:
            // 环回本地无认证：零取用、零注入。
            return (urlString, headers)
        case .headerAPIKey, .bearer, .queryToken, .signatureV4Family:
            guard let credentialReference = configuration.credentialReference,
                let pluginID = configuration.pluginID,
                let accountID = configuration.accountID
            else {
                throw PluginError.permissionDenied("远程提供方凭据绑定缺失")
            }
            // 恰一次受限取用（归属不符/已撤销由凭据库 permissionDenied 拒绝）。
            let credential = try credentialVault.resolve(
                credentialReference, plugin: pluginID, account: accountID)
            return credential.withSecret { secret in
                switch definition.authStyle {
                case .headerAPIKey:
                    let headerName = definition.authHeaderName ?? "X-Api-Key"
                    return (
                        urlString,
                        headers + [ProviderDirectoryHTTPHeaderField(name: headerName, value: secret)]
                    )
                case .bearer:
                    return (
                        urlString,
                        headers + [ProviderDirectoryHTTPHeaderField(
                            name: "Authorization", value: "Bearer \(secret)")]
                    )
                case .queryToken:
                    let queryName = definition.authQueryName ?? "access_token"
                    return (Self.appendingQueryItem(urlString, name: queryName, value: secret), headers)
                case .signatureV4Family:
                    let authorization = Self.signatureAuthorization(
                        secret: secret,
                        accessKeyID: configuration.accessKeyID,
                        method: definition.httpMethod,
                        urlString: urlString,
                        body: body
                    )
                    return (
                        urlString,
                        headers + [ProviderDirectoryHTTPHeaderField(
                            name: "Authorization", value: authorization)]
                    )
                case .noneLocal:
                    return (urlString, headers)
                }
            }
        }
    }

    /// SigV4 族最小派生（本波次冻结形态，非厂商互通签名）：
    /// 秘密在闭包内与方法、URL（查询剥离）、正文摘要拼接后求 SHA-256，
    /// 输出头只含访问密钥标识与派生摘要，原始秘密不进入头值。
    static func signatureAuthorization(
        secret: String,
        accessKeyID: String?,
        method: String,
        urlString: String,
        body: Data
    ) -> String {
        let urlWithoutQuery = urlString.split(separator: "?", omittingEmptySubsequences: false)
            .first.map(String.init) ?? urlString
        let material = "\(secret)|\(method)|\(urlWithoutQuery)|\(sha256Hex(body))"
        let signature = sha256Hex(Data(material.utf8))
        let credentialID = (accessKeyID?.isEmpty == false) ? accessKeyID! : "provider-directory"
        return "AWS4-HMAC-SHA256 Credential=\(credentialID)/provider-directory, Signature=\(signature)"
    }

    /// 追加查询项（保留既有查询；URL 解析失败时原样返回）。
    static func appendingQueryItem(_ urlString: String, name: String, value: String) -> String {
        guard var components = URLComponents(string: urlString) else { return urlString }
        components.queryItems = (components.queryItems ?? []) + [URLQueryItem(name: name, value: value)]
        return components.url?.absoluteString ?? urlString
    }

    /// SHA-256 小写十六进制（签名派生与上传摘要共用）。
    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 按段百分号编码对象键路径（RFC 3986 未保留字符除外，段间 `/` 保留）。
    public static func percentEncodedObjectKeyPath(_ objectKey: String) -> String {
        "/" + objectKey
            .split(separator: "/", omittingEmptySubsequences: false)
            .map(percentEncodedSegment)
            .joined(separator: "/")
    }

    private static func percentEncodedSegment(_ segment: Substring) -> String {
        var result = ""
        result.reserveCapacity(segment.utf8.count)
        for byte in segment.utf8 {
            switch byte {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x5F, 0x2E, 0x7E:
                result.append(Character(UnicodeScalar(byte)))
            default:
                result += String(format: "%%%02X", byte)
            }
        }
        return result
    }
}
