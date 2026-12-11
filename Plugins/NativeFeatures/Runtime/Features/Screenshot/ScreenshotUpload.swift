#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
import CryptoKit
import Foundation

enum ScreenshotUpload: String, CaseIterable, Identifiable, Codable {
    case tencent, qiniu, aliyun, s3, r2
    var id: Self { self }

    struct Field: Identifiable {
        let id: String
        let label: String
        let secret: Bool
        var required: Bool = true
    }

    var label: String {
        switch self {
        case .tencent: "腾讯云 COS"
        case .qiniu: "七牛 Kodo"
        case .aliyun: "阿里云 OSS"
        case .s3: "Amazon S3"
        case .r2: "Cloudflare R2"
        }
    }

    var fields: [Field] {
        let bucket = Field(id: "bucket", label: "Bucket", secret: false)
        let path = Field(id: "path", label: "对象路径前缀", secret: false, required: false)
        let publicURL = Field(id: "customUrl", label: "自定义访问地址", secret: false, required: false)
        let key = Field(id: "accessKeyId", label: "Access Key ID", secret: true)
        let secret = Field(id: "secretAccessKey", label: "Secret Access Key", secret: true)
        switch self {
        case .tencent:
            return [bucket, .init(id: "region", label: "地域", secret: false),
                    .init(id: "secretId", label: "Secret ID", secret: true),
                    .init(id: "secretKey", label: "Secret Key", secret: true), path, publicURL]
        case .qiniu:
            return [bucket, .init(id: "domain", label: "公开访问域名", secret: false),
                    .init(id: "region", label: "地域", secret: false, required: false),
                    .init(id: "accessKey", label: "Access Key", secret: true),
                    .init(id: "secretKey", label: "Secret Key", secret: true), path]
        case .aliyun:
            return [bucket, .init(id: "area", label: "地域", secret: false), key,
                    .init(id: "accessKeySecret", label: "Access Key Secret", secret: true), path, publicURL]
        case .s3:
            return [bucket, .init(id: "region", label: "地域", secret: false), key, secret,
                    .init(id: "sessionToken", label: "会话令牌", secret: true, required: false),
                    .init(id: "endpoint", label: "自定义 S3 端点", secret: false, required: false), path, publicURL]
        case .r2:
            return [bucket, .init(id: "accountId", label: "账户 ID", secret: false), key, secret, path, publicURL]
        }
    }

    var settings: SecureProviderSettings {
        .init(key: "uploader.\(rawValue).config", secretFields: Set(fields.filter(\.secret).map(\.id)))
    }

    var isEnabled: Bool {
        let preferences = UserDefaults.standard
        let key = "uploader.\(rawValue).enabled"
        if let enabled = preferences.object(forKey: key) as? Bool { return enabled }
        return preferences.data(forKey: settings.key) != nil
    }

    static var ready: [Self] {
        allCases.filter { $0.isEnabled && UserDefaults.standard.data(forKey: $0.settings.key) != nil }
    }

    func upload(data: Data, name: String, type: String,
                progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        guard isEnabled, let config = try settings.load(),
              fields.filter(\.required).allSatisfy({ !value(config, $0.id).isEmpty }),
              !data.isEmpty, data.count <= 100 * 1024 * 1024 else { throw CaptureError.configuration }
        let file = name.replacingOccurrences(of: "/", with: "_")
        let prefix = value(config, "path").split(separator: "/").filter { $0 != "." && $0 != ".." }
        let object = (prefix.map(String.init) + [file]).joined(separator: "/")
        let bucket = value(config, "bucket")
        guard Self.hostName(bucket) else { throw CaptureError.configuration }
        let url: URL
        switch self {
        case .s3, .r2:
            url = try await uploadS3(data, object: object, bucket: bucket, type: type,
                                     config: config, progress: progress)
        case .tencent:
            url = try await uploadCOS(data, object: object, bucket: bucket, type: type,
                                      config: config, progress: progress)
        case .aliyun:
            url = try await uploadOSS(data, object: object, bucket: bucket, type: type,
                                      config: config, progress: progress)
        case .qiniu:
            url = try await uploadQiniu(data, object: object, bucket: bucket, type: type,
                                        config: config, progress: progress)
        }
        let publicAddress = value(config, "customUrl")
        if !publicAddress.isEmpty {
            return try Self.objectURL(base: ScreenshotHTTP.endpoint(publicAddress), object: object)
        }
        return url
    }

    private func uploadS3(_ data: Data, object: String, bucket: String, type: String, config: [String: String],
                          progress: (@Sendable (Double) -> Void)?) async throws -> URL {
        let region = self == .r2 ? "auto" : value(config, "region")
        let account = value(config, "accountId")
        guard Self.hostName(region), self != .r2 || Self.hostName(account) else { throw CaptureError.configuration }
        let configured = value(config, "endpoint")
        let base: URL
        let path: String
        if self == .r2 {
            base = try ScreenshotHTTP.endpoint("https://\(account).r2.cloudflarestorage.com")
            path = "\(bucket)/\(object)"
        } else if !configured.isEmpty {
            base = try ScreenshotHTTP.endpoint(configured)
            path = "\(bucket)/\(object)"
        } else if bucket.contains(".") {
            base = try ScreenshotHTTP.endpoint("https://s3.\(region).amazonaws.com")
            path = "\(bucket)/\(object)"
        } else {
            base = try ScreenshotHTTP.endpoint("https://\(bucket).s3.\(region).amazonaws.com")
            path = object
        }
        let url = try Self.objectURL(base: base, object: path)
        let headers = try AWSObjectSignature.headers(url: url, region: region, data: data,
                                                     key: value(config, "accessKeyId"), secret: value(config, "secretAccessKey"),
                                                     token: value(config, "sessionToken"), now: Date())
        let typeHeaders = headers.merging(["Content-Type": type]) { _, new in new }
        _ = try await ScreenshotHTTP.shared.send(url, method: "PUT", headers: typeHeaders,
                                                 body: data, progress: progress)
        return url
    }

    private func uploadCOS(_ data: Data, object: String, bucket: String, type: String, config: [String: String],
                           progress: (@Sendable (Double) -> Void)?) async throws -> URL {
        let region = value(config, "region")
        guard Self.hostName(region) else { throw CaptureError.configuration }
        let host = "\(bucket).cos.\(region).myqcloud.com"
        let endpoint = try ScreenshotHTTP.endpoint("https://\(host)")
        let url = try Self.objectURL(base: endpoint, object: object)
        let authorization = COSObjectSignature.authorization(
            host: host, object: object, secretId: value(config, "secretId"),
            secretKey: value(config, "secretKey"), start: Int(Date().timeIntervalSince1970)
        )
        _ = try await ScreenshotHTTP.shared.send(url, method: "PUT", headers: [
            "Authorization": authorization, "Content-Type": type
        ], body: data, progress: progress)
        return url
    }

    private func uploadOSS(_ data: Data, object: String, bucket: String, type: String, config: [String: String],
                           progress: (@Sendable (Double) -> Void)?) async throws -> URL {
        var region = value(config, "area").replacingOccurrences(of: ".aliyuncs.com", with: "")
        if !region.hasPrefix("oss-") { region = "oss-" + region }
        guard Self.hostName(region) else { throw CaptureError.configuration }
        let endpoint = try ScreenshotHTTP.endpoint("https://\(bucket).\(region).aliyuncs.com")
        let url = try Self.objectURL(base: endpoint, object: object)
        let date = OSSObjectSignature.date(Date())
        let authorization = OSSObjectSignature.authorization(
            bucket: bucket, object: object, contentType: type,
            accessKeyId: value(config, "accessKeyId"), secret: value(config, "accessKeySecret"), date: date
        )
        _ = try await ScreenshotHTTP.shared.send(url, method: "PUT", headers: [
            "Authorization": authorization, "Content-Type": type, "Date": date
        ], body: data, progress: progress)
        return url
    }

    private func uploadQiniu(_ data: Data, object: String, bucket: String, type: String, config: [String: String],
                             progress: (@Sendable (Double) -> Void)?) async throws -> URL {
        let region = value(config, "region")
        let hosts = ["z1": "upload-z1.qiniup.com", "z2": "upload-z2.qiniup.com",
                     "na0": "upload-na0.qiniup.com", "as0": "upload-as0.qiniup.com", "cn-east-2": "upload-cn-east-2.qiniup.com"]
        let url = try ScreenshotHTTP.endpoint("https://\(hosts[region] ?? "upload.qiniup.com")")
        let policy = try QiniuUploadToken.policy(
            bucket: bucket, object: object, deadline: Int(Date().timeIntervalSince1970) + 900
        )
        let token = QiniuUploadToken.token(
            accessKey: value(config, "accessKey"), secretKey: value(config, "secretKey"), policy: policy
        )
        let boundary = UUID().uuidString
        var multipart = Data()
        for (name, value) in [("token", token), ("key", object)] {
            multipart.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        multipart.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"upload\"\r\nContent-Type: \(type)\r\n\r\n".utf8))
        multipart.append(data)
        multipart.append(Data("\r\n--\(boundary)--\r\n".utf8))
        _ = try await ScreenshotHTTP.shared.send(url, headers: ["Content-Type": "multipart/form-data; boundary=\(boundary)"],
                                                 body: multipart, progress: progress)
        let domain = value(config, "domain")
        let endpoint = try ScreenshotHTTP.endpoint(domain.contains("://") ? domain : "https://\(domain)")
        return try Self.objectURL(base: endpoint, object: object)
    }

    static func objectURL(base: URL, object: String) throws -> URL {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false),
              components.query == nil, components.fragment == nil else { throw CaptureError.configuration }
        let basePath = components.percentEncodedPath.hasSuffix("/") ? String(components.percentEncodedPath.dropLast()) : components.percentEncodedPath
        let suffix = object.split(separator: "/").map { ScreenshotHTTP.encode(String($0)) }.joined(separator: "/")
        components.percentEncodedPath = basePath + "/" + suffix
        guard let url = components.url else { throw CaptureError.configuration }
        return url
    }

    static func hostName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
            (97...122).contains($0) || $0 == 45 || $0 == 46 }
    }

    private func value(_ config: [String: String], _ key: String) -> String { ScreenshotServices.value(config, key) }
}

/// 腾讯云 COS 的 `q-sign-algorithm=sha1` 签名。时间作为参数注入，便于固定输入断言签名输出。
enum COSObjectSignature {
    static func authorization(host: String, object: String, secretId: String,
                              secretKey: String, start: Int) -> String {
        let duration = "\(start - 30);\(start + 900)"
        let signatureKey = ScreenshotHTTP.hex(ScreenshotHTTP.hmacSHA1(secretKey, duration))
        let canonical = "put\n/\(object)\n\nhost=\(ScreenshotHTTP.encode(host))\n"
        let messageSHA1 = ScreenshotHTTP.hex(Insecure.SHA1.hash(data: Data(canonical.utf8)))
        let message = "sha1\n\(duration)\n\(messageSHA1)\n"
        let signature = ScreenshotHTTP.hex(ScreenshotHTTP.hmacSHA1(signatureKey, message))
        return "q-sign-algorithm=sha1&q-ak=\(secretId)&q-sign-time=\(duration)&q-key-time=\(duration)&q-header-list=host&q-url-param-list=&q-signature=\(signature)"
    }
}

/// 阿里云 OSS 的 `OSS AccessKey:Signature` 头。日期由调用方传入，测试使用固定时间。
enum OSSObjectSignature {
    static func date(_ now: Date) -> String {
        ScreenshotHTTP.date(now, format: "EEE, dd MMM yyyy HH:mm:ss 'GMT'")
    }

    static func authorization(bucket: String, object: String, contentType: String,
                              accessKeyId: String, secret: String, date: String) -> String {
        let canonical = "PUT\n\n\(contentType)\n\(date)\n/\(bucket)/\(object)"
        let signature = ScreenshotHTTP.hmacSHA1(secret, canonical).base64EncodedString()
        return "OSS \(accessKeyId):\(signature)"
    }
}

/// 七牛 Kodo 的上传凭证：`AccessKey:base64URL(HMAC-SHA1(secretKey, policy)):policy`。
enum QiniuUploadToken {
    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    }

    static func policy(bucket: String, object: String, deadline: Int) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: [
            "scope": "\(bucket):\(object)", "deadline": deadline, "insertOnly": 1
        ])
        return base64URL(data)
    }

    static func token(accessKey: String, secretKey: String, policy: String) -> String {
        "\(accessKey):\(base64URL(ScreenshotHTTP.hmacSHA1(secretKey, policy))):\(policy)"
    }
}

enum AWSObjectSignature {
    static func headers(url: URL, region: String, data: Data, key: String,
                        secret: String, token: String, now: Date) throws -> [String: String] {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host, components.query == nil else { throw CaptureError.configuration }
        let address = host + (components.port.map { ":\($0)" } ?? "")
        let payload = ScreenshotHTTP.sha256(data)
        let timestamp = ScreenshotHTTP.date(now, format: "yyyyMMdd'T'HHmmss'Z'")
        let day = ScreenshotHTTP.date(now, format: "yyyyMMdd")
        var headers = ["host": address, "x-amz-content-sha256": payload, "x-amz-date": timestamp]
        if !token.isEmpty { headers["x-amz-security-token"] = token }
        let names = headers.keys.sorted()
        let canonicalHeaders = names.map { "\($0):\(headers[$0, default: ""])\n" }.joined()
        let signedHeaders = names.joined(separator: ";")
        let canonical = ["PUT", components.percentEncodedPath, "", canonicalHeaders, signedHeaders, payload].joined(separator: "\n")
        let scope = "\(day)/\(region)/s3/aws4_request"
        let message = "AWS4-HMAC-SHA256\n\(timestamp)\n\(scope)\n\(ScreenshotHTTP.sha256(Data(canonical.utf8)))"
        let dayKey = ScreenshotHTTP.hmac256(Data(("AWS4" + secret).utf8), day)
        let regionKey = ScreenshotHTTP.hmac256(dayKey, region)
        let service = ScreenshotHTTP.hmac256(regionKey, "s3")
        let request = ScreenshotHTTP.hmac256(service, "aws4_request")
        let signature = ScreenshotHTTP.hex(ScreenshotHTTP.hmac256(request, message))
        headers["Authorization"] = "AWS4-HMAC-SHA256 Credential=\(key)/\(scope), SignedHeaders=\(signedHeaders), Signature=\(signature)"
        return headers
    }
}

#endif
