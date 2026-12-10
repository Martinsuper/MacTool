//
// AmazonS3UploadProvider.swift
// MacTool 插件平台 · PlatformServices 模块 · Providers/Upload（T53）
//
// 首个上传 Provider：Amazon S3 虚拟主机风格 PUT 与 SigV4 签名
// （冻结目录条目 `mactool.provider.upload.amazon-s3`，能力
// `network.egress` + `storage.write`）：
// - 请求字段先经冻结契约 DTO（`UploadRequest`）构造校验，本类型不
//   另造分叉校验；另行核对载荷字节数/摘要与 DTO 期望值是否一致，
//   不一致在签名与发送之前拒绝；
// - 规范请求为纯逻辑：虚拟主机 URL、按段百分号编码的对象键路径、
//   排序查询、排序签名头、载荷 SHA-256；日期与区域由注入值决定，
//   同输入同输出（确定性）；
// - 签名只在 `CredentialUse.withSecret` 闭包内由秘密派生：访问密钥
//   标识可进入 Authorization 头，秘密值本身不进入请求对象之外的
//   输出、日志与错误；请求描述不含 Authorization 内容。
//
// 模块边界：只允许 import PluginSDK、Foundation 与系统框架 CryptoKit
// （T23 先例）。真实网络发送不在本波次，由注入传输缝隙承担。
//
// swiftlint:disable force_try
// 理由：提供方与能力标识均为冻结目录字面量，构造失败属编程错误。

import CryptoKit
import Foundation
import PluginSDK

// MARK: - 配置

/// Amazon S3 上传配置：桶、区域与访问密钥标识为非秘密配置；秘密只经
/// 凭据库按（插件, 账户, 引用）受限取用，不在此保存。
public struct AmazonS3UploadConfiguration: Sendable, Hashable {
    /// S3 桶名（小写字母/数字/点/连字符，首尾为字母或数字，无连续点）。
    public let bucket: String
    /// SigV4 区域（如 `us-east-1`）。
    public let region: String
    /// 访问密钥标识（可进入 Authorization 头，非秘密本身）。
    public let accessKeyID: String
    /// 凭据引用：凭据库查表令牌，不等于秘密。
    public let credentialReference: CredentialReference
    /// 凭据归属插件（宿主权威身份）。
    public let pluginID: PluginID
    /// 凭据归属账户（宿主作用域键）。
    public let accountID: PluginAccountID
    /// 账户配置引用：必须与 `UploadRequest.accountRef` 一致。
    public let accountRef: String

    public init(
        bucket: String,
        region: String,
        accessKeyID: String,
        credentialReference: CredentialReference,
        pluginID: PluginID,
        accountID: PluginAccountID,
        accountRef: String
    ) throws {
        guard Self.isValidBucket(bucket) else {
            throw PluginError.invalidState("S3 桶名配置非法")
        }
        guard Self.isValidRegion(region) else {
            throw PluginError.invalidState("S3 区域配置非法")
        }
        guard Self.isValidAccessKeyID(accessKeyID) else {
            throw PluginError.invalidState("S3 访问密钥标识配置非法")
        }
        guard Self.isValidAccountReference(accountRef) else {
            throw PluginError.invalidState("上传账户引用配置非法")
        }
        self.bucket = bucket
        self.region = region
        self.accessKeyID = accessKeyID
        self.credentialReference = credentialReference
        self.pluginID = pluginID
        self.accountID = accountID
        self.accountRef = accountRef
    }

    private static func isValidBucket(_ bucket: String) -> Bool {
        guard (3...63).contains(bucket.utf8.count),
            !bucket.hasPrefix("."), !bucket.hasSuffix("."),
            !bucket.contains("..")
        else { return false }
        let scalars = Array(bucket.unicodeScalars)
        guard let first = scalars.first, let last = scalars.last,
            isLowercaseAlphanumeric(first), isLowercaseAlphanumeric(last)
        else { return false }
        return scalars.allSatisfy { scalar in
            isLowercaseAlphanumeric(scalar) || scalar == "." || scalar == "-"
        }
    }

    private static func isValidRegion(_ region: String) -> Bool {
        guard (1...32).contains(region.utf8.count) else { return false }
        let scalars = Array(region.unicodeScalars)
        guard let first = scalars.first, let last = scalars.last,
            isLowercaseAlphanumeric(first), isLowercaseAlphanumeric(last)
        else { return false }
        return scalars.allSatisfy { scalar in
            isLowercaseAlphanumeric(scalar) || scalar == "-"
        }
    }

    private static func isValidAccessKeyID(_ value: String) -> Bool {
        // Authorization 中以 `Credential=<标识>/<范围>` 出现，故拒绝
        // 空白、控制字符与会破坏头格式的 `,`、`/`、`=`。
        guard !value.isEmpty, value.utf8.count <= 128 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (0x21...0x7E).contains(scalar.value)
                && scalar.value != 0x2C && scalar.value != 0x2F && scalar.value != 0x3D
        }
    }

    private static func isValidAccountReference(_ value: String) -> Bool {
        // 与冻结 DTO 的账户引用口径一致（非空、不超长、无空白/控制字符）；
        // 请求侧本身已由 `UploadRequest` 构造校验，此处只校验配置副本。
        guard !value.isEmpty, value.unicodeScalars.count <= 128,
            value.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value != 0x7F })
        else { return false }
        return true
    }

    private static func isLowercaseAlphanumeric(_ scalar: UnicodeScalar) -> Bool {
        (0x61...0x7A).contains(scalar.value) || (0x30...0x39).contains(scalar.value)
    }
}

// MARK: - 规范请求与已签名请求

/// S3 规范查询项（名称/值均为未编码原文，构造时统一百分号编码并排序）。
public struct AmazonS3QueryItem: Sendable, Equatable, Hashable {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// HTTP 头字段（规范名排序后保持顺序；已签名请求中 Authorization 居末）。
public struct UploadHTTPHeaderField: Sendable, Equatable, Hashable {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// 未签名规范请求：纯逻辑值类型，不含任何秘密材料；字段可逐项断言。
public struct AmazonS3CanonicalRequest: Sendable, Equatable {
    /// HTTP 方法，恒为 `PUT`。
    public let method: String
    /// 完整请求 URL（含排序查询；scheme 恒为 https）。
    public let urlString: String
    /// 访问 URL（不含查询），供成功终态回填。
    public let accessURLString: String
    /// 虚拟主机：`<bucket>.s3.<region>.amazonaws.com`。
    public let host: String
    /// 桶名（成功终态对象标识兜底时使用）。
    public let bucket: String
    /// 原始对象键（DTO 已校验）。
    public let objectKey: String
    /// 编码后的规范 URI（含前导 `/`）。
    public let canonicalURI: String
    /// 排序并编码后的规范查询串（无查询时为空串）。
    public let canonicalQueryString: String
    /// 参与签名的头字段（小写名，按名排序）。
    public let headerFields: [UploadHTTPHeaderField]
    /// 已签名头清单（小写名，排序）。
    public let signedHeaders: [String]
    /// 已签名头清单串（`name;name` 形式）。
    public let signedHeadersString: String
    /// 规范请求串（方法/路径/查询/头/清单/载荷摘要）。
    public let canonicalRequest: String
    /// 载荷 SHA-256（小写十六进制）。
    public let payloadSHA256: String
    /// 载荷字节数。
    public let payloadByteCount: Int
    /// 载荷正文（随规范请求传递，供签名步组装已签名请求正文）。
    public let payload: Data
    /// SigV4 时间戳（如 `20261210T120000Z`）。
    public let amzDate: String
    /// SigV4 日期戳（如 `20261210`）。
    public let dateStamp: String
    /// 凭据范围（`日期/区域/s3/aws4_request`）。
    public let credentialScope: String
}

/// 已签名 PUT 请求：交给注入传输发送。头集合含 Authorization（内含由
/// 秘密派生的签名原文），但不含秘密值本身；描述刻意不输出头内容。
public struct SignedUploadHTTPRequest: Sendable, Equatable, CustomStringConvertible {
    public let method: String
    public let urlString: String
    public let host: String
    public let canonicalURI: String
    public let canonicalQueryString: String
    /// 全部请求头（签名头按序在前，Authorization 在末）。
    public let headers: [UploadHTTPHeaderField]
    /// 已签名头清单（小写名，排序）。
    public let signedHeaders: [String]
    /// 规范请求串（不含秘密；便于测试独立复算与传输适配）。
    public let canonicalRequest: String
    /// 凭据范围。
    public let credentialScope: String
    /// 载荷 SHA-256。
    public let payloadSHA256: String
    /// 请求正文（载荷字节）。
    public let payload: Data

    init(
        method: String,
        urlString: String,
        host: String,
        canonicalURI: String,
        canonicalQueryString: String,
        headers: [UploadHTTPHeaderField],
        signedHeaders: [String],
        canonicalRequest: String,
        credentialScope: String,
        payloadSHA256: String,
        payload: Data
    ) {
        self.method = method
        self.urlString = urlString
        self.host = host
        self.canonicalURI = canonicalURI
        self.canonicalQueryString = canonicalQueryString
        self.headers = headers
        self.signedHeaders = signedHeaders
        self.canonicalRequest = canonicalRequest
        self.credentialScope = credentialScope
        self.payloadSHA256 = payloadSHA256
        self.payload = payload
    }

    /// 只输出请求形状，不输出头值（避免 Authorization 经描述外泄）。
    public var description: String {
        "SignedUploadHTTPRequest(\(method) \(host)\(canonicalURI), "
            + "signedHeaders=[\(signedHeaders.joined(separator: ","))], "
            + "payloadBytes=\(payload.count))"
    }
}

// MARK: - 签名提供者协议

/// 规范请求构造与签名缝隙：协调器在目的地策略校验通过后才调用
/// `sign`，策略拒绝时签名调用次数必须为零（测试以计数替身断言）。
public protocol UploadRequestSigning: Sendable {
    /// 本提供者配置（桶/区域/凭据绑定）。
    var configuration: AmazonS3UploadConfiguration { get }

    /// 构造未签名规范请求（纯逻辑，不接触秘密）。
    func makeCanonicalRequest(
        request: UploadRequest,
        payload: Data,
        now: Date,
        queryItems: [AmazonS3QueryItem]
    ) throws -> AmazonS3CanonicalRequest

    /// 在凭据受限闭包内派生签名并组装已签名请求。
    func sign(
        canonical: AmazonS3CanonicalRequest,
        credential: CredentialUse
    ) -> SignedUploadHTTPRequest
}

// MARK: - Amazon S3 提供者

/// Amazon S3 上传提供者（T53 首批）：目录条目与冻结契约一致。
public struct AmazonS3UploadProvider: Sendable {
    /// 冻结目录 ProviderID 原文。
    public static let providerRawValue = "mactool.provider.upload.amazon-s3"

    /// 冻结目录 ProviderID（原文为编译期常量，校验必过）。
    public static let providerID: ProviderID = try! ProviderID(providerRawValue)

    /// 声明能力：与目录条目一致（网络出口 + 存储写入）。
    public static let declaredCapabilities: [CapabilityID] = [
        FileNetworkCapability.networkEgress,
        try! CapabilityID("storage.write")
    ]

    public let configuration: AmazonS3UploadConfiguration

    public init(configuration: AmazonS3UploadConfiguration) {
        self.configuration = configuration
    }

    /// 载荷 SHA-256（小写十六进制）。
    public static func payloadSHA256Hex(_ payload: Data) -> String {
        SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
    }

    /// 构造规范请求：先核对载荷与 DTO 期望值（字节数/摘要），再组装
    /// 虚拟主机 URL、编码路径、排序查询与排序签名头。全程不接触秘密。
    public func makeCanonicalRequest(
        request: UploadRequest,
        payload: Data,
        now: Date,
        queryItems: [AmazonS3QueryItem] = []
    ) throws -> AmazonS3CanonicalRequest {
        if let expected = request.byteLength, expected != Int64(payload.count) {
            throw PluginError.invalidState("上传载荷字节数与请求预期不一致")
        }
        let payloadHash = Self.payloadSHA256Hex(payload)
        if let expectedSHA256 = request.sha256, expectedSHA256 != payloadHash {
            throw PluginError.invalidState("上传载荷摘要与请求预期不一致")
        }

        let host = "\(configuration.bucket).s3.\(configuration.region).amazonaws.com"
        let canonicalURI = "/" + request.objectKey
            .split(separator: "/", omittingEmptySubsequences: false)
            .map { Self.percentEncodeSegment(String($0)) }
            .joined(separator: "/")
        let canonicalQueryString = queryItems
            .sorted { left, right in
                left.name != right.name ? left.name < right.name : left.value < right.value
            }
            .map { "\(Self.percentEncodeSegment($0.name))=\(Self.percentEncodeSegment($0.value))" }
            .joined(separator: "&")

        let (amzDate, dateStamp) = Self.timestamps(now)
        var fields: [UploadHTTPHeaderField] = []
        if let mimeType = request.mimeType {
            fields.append(UploadHTTPHeaderField(name: "content-type", value: mimeType))
        }
        fields.append(UploadHTTPHeaderField(name: "host", value: host))
        fields.append(UploadHTTPHeaderField(name: "x-amz-content-sha256", value: payloadHash))
        fields.append(UploadHTTPHeaderField(name: "x-amz-date", value: amzDate))
        fields.sort { $0.name < $1.name }

        let signedHeaders = fields.map(\.name)
        let canonicalHeaders = fields.map { "\($0.name):\($0.value)" }
            .joined(separator: "\n") + "\n"
        let canonicalRequest = [
            "PUT",
            canonicalURI,
            canonicalQueryString,
            canonicalHeaders,
            signedHeaders.joined(separator: ";"),
            payloadHash
        ].joined(separator: "\n")

        let accessURLString = "https://\(host)\(canonicalURI)"
        let urlString = canonicalQueryString.isEmpty
            ? accessURLString
            : "\(accessURLString)?\(canonicalQueryString)"

        return AmazonS3CanonicalRequest(
            method: "PUT",
            urlString: urlString,
            accessURLString: accessURLString,
            host: host,
            bucket: configuration.bucket,
            objectKey: request.objectKey,
            canonicalURI: canonicalURI,
            canonicalQueryString: canonicalQueryString,
            headerFields: fields,
            signedHeaders: signedHeaders,
            signedHeadersString: signedHeaders.joined(separator: ";"),
            canonicalRequest: canonicalRequest,
            payloadSHA256: payloadHash,
            payloadByteCount: payload.count,
            payload: payload,
            amzDate: amzDate,
            dateStamp: dateStamp,
            credentialScope: "\(dateStamp)/\(configuration.region)/s3/aws4_request"
        )
    }

    /// 签名：秘密只在 `withSecret` 闭包内参与 HMAC 派生；闭包外只存在
    /// 派生签名与访问密钥标识，秘密值不进入返回值之外的任何结构。
    public func sign(
        canonical: AmazonS3CanonicalRequest,
        credential: CredentialUse
    ) -> SignedUploadHTTPRequest {
        let stringToSign = [
            "AWS4-HMAC-SHA256",
            canonical.amzDate,
            canonical.credentialScope,
            Self.payloadSHA256Hex(Data(canonical.canonicalRequest.utf8))
        ].joined(separator: "\n")

        let headers = credential.withSecret { secret in
            let signature = Self.deriveSignature(
                secret: secret,
                dateStamp: canonical.dateStamp,
                region: configuration.region,
                stringToSign: stringToSign
            )
            let authorization = "AWS4-HMAC-SHA256 "
                + "Credential=\(configuration.accessKeyID)/\(canonical.credentialScope), "
                + "SignedHeaders=\(canonical.signedHeadersString), "
                + "Signature=\(signature)"
            var fields = canonical.headerFields.map {
                UploadHTTPHeaderField(name: Self.displayHeaderName($0.name), value: $0.value)
            }
            fields.append(UploadHTTPHeaderField(name: "Authorization", value: authorization))
            return fields
        }

        return SignedUploadHTTPRequest(
            method: canonical.method,
            urlString: canonical.urlString,
            host: canonical.host,
            canonicalURI: canonical.canonicalURI,
            canonicalQueryString: canonical.canonicalQueryString,
            headers: headers,
            signedHeaders: canonical.signedHeaders,
            canonicalRequest: canonical.canonicalRequest,
            credentialScope: canonical.credentialScope,
            payloadSHA256: canonical.payloadSHA256,
            payload: canonical.payload
        )
    }

    /// 一步式便捷构造（规范请求 + 签名），供测试与简单调用方使用。
    public func makeSignedRequest(
        request: UploadRequest,
        payload: Data,
        credential: CredentialUse,
        now: Date,
        queryItems: [AmazonS3QueryItem] = []
    ) throws -> SignedUploadHTTPRequest {
        let canonical = try makeCanonicalRequest(
            request: request, payload: payload, now: now, queryItems: queryItems)
        return sign(canonical: canonical, credential: credential)
    }

    // MARK: SigV4 派生

    private static func deriveSignature(
        secret: String,
        dateStamp: String,
        region: String,
        stringToSign: String
    ) -> String {
        let kDate = hmacSHA256(
            key: Data("AWS4\(secret)".utf8), message: Data(dateStamp.utf8))
        let kRegion = hmacSHA256(key: kDate, message: Data(region.utf8))
        let kService = hmacSHA256(key: kRegion, message: Data("s3".utf8))
        let kSigning = hmacSHA256(key: kService, message: Data("aws4_request".utf8))
        let signature = hmacSHA256(key: kSigning, message: Data(stringToSign.utf8))
        return signature.map { String(format: "%02x", $0) }.joined()
    }

    private static func hmacSHA256(key: Data, message: Data) -> Data {
        let mac = HMAC<SHA256>.authenticationCode(
            for: message, using: SymmetricKey(data: key))
        return Data(mac)
    }

    private static func timestamps(_ date: Date) -> (amzDate: String, dateStamp: String) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let amzDate = formatter.string(from: date)
        formatter.dateFormat = "yyyyMMdd"
        return (amzDate, formatter.string(from: date))
    }

    /// RFC 3986 未保留字符集之外的字节一律百分号编码（大写十六进制）。
    private static func percentEncodeSegment(_ segment: String) -> String {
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

    /// 小写头名转显示形式（各段首字母大写，如 `x-amz-date` → `X-Amz-Date`）。
    private static func displayHeaderName(_ lowercaseName: String) -> String {
        lowercaseName.split(separator: "-", omittingEmptySubsequences: false)
            .map { part in
                guard let first = part.first else { return "" }
                return first.uppercased() + String(part.dropFirst())
            }
            .joined(separator: "-")
    }
}

extension AmazonS3UploadProvider: UploadRequestSigning {}
// swiftlint:enable force_try
