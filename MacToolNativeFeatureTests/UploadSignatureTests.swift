import Foundation
@testable import NativeFeatureRuntime
import XCTest

/// 四家云上传签名的确定性测试：固定凭据、固定时间、固定内容，断言签名字符串。
/// 参考值由独立实现（Python hashlib/hmac + AWS SigV4 规范）计算，不是对被测代码的录制。
final class UploadSignatureTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000) // 2023-11-14T22:13:20Z
    private let accessKey = "AKIDEXAMPLE"
    private let secretKey = "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
    private let payload = Data("hello screenshot".utf8)
    private let payloadSHA256 = "126bafdfdb1d50c2d761ba3f4e5287fd0636e362aca3edfc7e44e610feafe9fc"
    private let emptySHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

    // MARK: - AWS S3 / R2 (SigV4)

    func testAWSHeadersMatchReferenceSignature() throws {
        let url = try XCTUnwrap(URL(string: "https://example-bucket.s3.eu-central-1.amazonaws.com/shots/shot.png"))
        let headers = try AWSObjectSignature.headers(
            url: url, region: "eu-central-1", data: payload,
            key: accessKey, secret: secretKey, token: "", now: now
        )
        XCTAssertEqual(headers["x-amz-date"], "20231114T221320Z")
        XCTAssertEqual(headers["x-amz-content-sha256"], payloadSHA256)
        XCTAssertEqual(headers["host"], "example-bucket.s3.eu-central-1.amazonaws.com")
        XCTAssertNil(headers["x-amz-security-token"])
        XCTAssertEqual(headers["Authorization"], "AWS4-HMAC-SHA256 Credential=\(accessKey)/20231114/eu-central-1/s3/aws4_request, "
            + "SignedHeaders=host;x-amz-content-sha256;x-amz-date, "
            + "Signature=206a298aeb00fdf403f3a22190438e00dcd84d0ea0c22e92989aa8a472f50433")
    }

    func testAWSSessionTokenIsIncludedInSignedHeaders() throws {
        let url = try XCTUnwrap(URL(string: "https://example-bucket.s3.eu-central-1.amazonaws.com/shots/shot.png"))
        let headers = try AWSObjectSignature.headers(
            url: url, region: "eu-central-1", data: payload,
            key: accessKey, secret: secretKey, token: "session-token-value", now: now
        )
        XCTAssertEqual(headers["x-amz-security-token"], "session-token-value")
        XCTAssertEqual(headers["Authorization"], "AWS4-HMAC-SHA256 Credential=\(accessKey)/20231114/eu-central-1/s3/aws4_request, "
            + "SignedHeaders=host;x-amz-content-sha256;x-amz-date;x-amz-security-token, "
            + "Signature=d07c4b699959741534e5c47bdd44a7ab0fdeee9f7797f3e64b8ed75abca1ba3b")
    }

    func testAWSSignedHostKeepsExplicitPort() throws {
        let url = try XCTUnwrap(URL(string: "https://example.test:9000/bucket/shot.png"))
        let headers = try AWSObjectSignature.headers(
            url: url, region: "us-east-1", data: Data(),
            key: accessKey, secret: secretKey, token: "", now: now
        )
        XCTAssertEqual(headers["host"], "example.test:9000")
        XCTAssertEqual(headers["x-amz-content-sha256"], emptySHA256)
        XCTAssertEqual(headers["Authorization"], "AWS4-HMAC-SHA256 Credential=\(accessKey)/20231114/us-east-1/s3/aws4_request, "
            + "SignedHeaders=host;x-amz-content-sha256;x-amz-date, "
            + "Signature=1e29d1c77acb8ef0fd6089d7926d8a549dd22f774278e7ec8740659605feeaf2")
    }

    func testAWSRejectsURLWithQueryOrWithoutHost() throws {
        let query = try XCTUnwrap(URL(string: "https://example-bucket.s3.eu-central-1.amazonaws.com/shot.png?acl=private"))
        XCTAssertThrowsError(try AWSObjectSignature.headers(
            url: query, region: "eu-central-1", data: payload,
            key: accessKey, secret: secretKey, token: "", now: now
        ))
        let relative = try XCTUnwrap(URL(string: "/shots/shot.png"))
        XCTAssertThrowsError(try AWSObjectSignature.headers(
            url: relative, region: "eu-central-1", data: payload,
            key: accessKey, secret: secretKey, token: "", now: now
        ))
    }

    // MARK: - 腾讯云 COS (q-sign-algorithm=sha1)

    func testCOSAuthorizationMatchesReferenceSignature() {
        let authorization = COSObjectSignature.authorization(
            host: "bucket-1250000000.cos.ap-guangzhou.myqcloud.com",
            object: "shots/shot.png", secretId: "AKIDCOSEXAMPLE",
            secretKey: "cos-secret-key", start: 1_700_000_000
        )
        XCTAssertEqual(authorization, "q-sign-algorithm=sha1&q-ak=AKIDCOSEXAMPLE"
            + "&q-sign-time=1699999970;1700000900&q-key-time=1699999970;1700000900"
            + "&q-header-list=host&q-url-param-list=&q-signature=ea5a36603496a68dd3fb0809d1fc01ce5640f05e")
    }

    func testCOSAuthorizationIsStableAndNeverLeaksSecretKey() {
        let first = COSObjectSignature.authorization(
            host: "bucket-1250000000.cos.ap-guangzhou.myqcloud.com", object: "shots/shot.png",
            secretId: "id", secretKey: "super-secret", start: 1_700_000_000
        )
        let second = COSObjectSignature.authorization(
            host: "bucket-1250000000.cos.ap-guangzhou.myqcloud.com", object: "shots/shot.png",
            secretId: "id", secretKey: "super-secret", start: 1_700_000_000
        )
        XCTAssertEqual(first, second)
        XCTAssertTrue(first.hasPrefix("q-sign-algorithm=sha1&q-ak=id&q-sign-time=1699999970;1700000900&"))
        XCTAssertFalse(first.contains("super-secret"))
        let signature = first.components(separatedBy: "q-signature=").last ?? ""
        XCTAssertEqual(signature.count, 40, "COS 签名为 40 位 SHA1 十六进制")
    }

    // MARK: - 阿里云 OSS

    func testOSSDateAndAuthorizationMatchReference() {
        XCTAssertEqual(OSSObjectSignature.date(now), "Tue, 14 Nov 2023 22:13:20 GMT")
        let authorization = OSSObjectSignature.authorization(
            bucket: "oss-bucket", object: "shots/shot.png", contentType: "image/png",
            accessKeyId: "LTAIEXAMPLE", secret: "oss-secret-key",
            date: OSSObjectSignature.date(now)
        )
        XCTAssertEqual(authorization, "OSS LTAIEXAMPLE:0HAgiZK32sKqPnCyURN1kkfJK2M=")
    }

    func testOSSDateUsesFixedEnglishLocale() {
        XCTAssertEqual(OSSObjectSignature.date(Date(timeIntervalSince1970: 0)), "Thu, 01 Jan 1970 00:00:00 GMT")
    }

    // MARK: - 七牛 Kodo

    func testQiniuTokenMatchesReferenceSignature() {
        let token = QiniuUploadToken.token(accessKey: "QI_ACCESS", secretKey: "qiniu-secret-key", policy: "cG9saWN5")
        XCTAssertEqual(token, "QI_ACCESS:q468PaKA6NFk-1zePkMjEve7qfQ=:cG9saWN5")
    }

    func testQiniuPolicyEncodesScopeDeadlineAndInsertOnly() throws {
        let policy = try QiniuUploadToken.policy(bucket: "bucket-1", object: "shots/shot.png", deadline: 1_700_000_900)
        let base64 = policy.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padded = base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4)
        let data = try XCTUnwrap(Data(base64Encoded: padded))
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(decoded["scope"] as? String, "bucket-1:shots/shot.png")
        XCTAssertEqual(decoded["deadline"] as? Int, 1_700_000_900)
        XCTAssertEqual(decoded["insertOnly"] as? Int, 1)
        XCTAssertFalse(policy.contains("+"))
        XCTAssertFalse(policy.contains("/"))
    }

    func testQiniuBase64URLKeepsURLSafeAlphabet() {
        // 0xFB 0xFF 的标准 base64 是 "+/8="，恰好覆盖需要替换的两个字符。
        XCTAssertEqual(QiniuUploadToken.base64URL(Data([0xfb, 0xff])), "-_8=")
        XCTAssertEqual(QiniuUploadToken.base64URL(Data("policy".utf8)), "cG9saWN5")
    }

    // MARK: - 对象路径拼接

    func testObjectURLJoinsBasePathAndEscapesSegments() throws {
        let base = try XCTUnwrap(URL(string: "https://cdn.example.test/v1/"))
        let url = try ScreenshotUpload.objectURL(base: base, object: "shots/截图 1.png")
        XCTAssertEqual(url.absoluteString, "https://cdn.example.test/v1/shots/%E6%88%AA%E5%9B%BE%201.png")
    }

    func testObjectURLWithoutTrailingSlashAddsOneSeparator() throws {
        let base = try XCTUnwrap(URL(string: "https://cdn.example.test/assets"))
        let url = try ScreenshotUpload.objectURL(base: base, object: "shot.png")
        XCTAssertEqual(url.absoluteString, "https://cdn.example.test/assets/shot.png")
    }

    func testObjectURLRejectsQueryAndFragmentBases() throws {
        let query = try XCTUnwrap(URL(string: "https://cdn.example.test/v1?token=1"))
        XCTAssertThrowsError(try ScreenshotUpload.objectURL(base: query, object: "shot.png"))
        let fragment = try XCTUnwrap(URL(string: "https://cdn.example.test/v1#top"))
        XCTAssertThrowsError(try ScreenshotUpload.objectURL(base: fragment, object: "shot.png"))
    }

    func testObjectURLCollapsesDuplicateSeparators() throws {
        let base = try XCTUnwrap(URL(string: "https://cdn.example.test/v1"))
        let url = try ScreenshotUpload.objectURL(base: base, object: "shots//shot.png")
        XCTAssertEqual(url.absoluteString, "https://cdn.example.test/v1/shots/shot.png")
    }

    // MARK: - Bucket / 地域主机名白名单

    func testHostNameAcceptsDNSLabelsAndRejectsInjection() {
        XCTAssertTrue(ScreenshotUpload.hostName("example-bucket"))
        XCTAssertTrue(ScreenshotUpload.hostName("oss-cn-hangzhou"))
        XCTAssertTrue(ScreenshotUpload.hostName("1.2.3.4"))
        XCTAssertTrue(ScreenshotUpload.hostName("Example.COM"))
        XCTAssertFalse(ScreenshotUpload.hostName(""))
        XCTAssertFalse(ScreenshotUpload.hostName("bad_host"))
        XCTAssertFalse(ScreenshotUpload.hostName("bucket/../../etc"))
        XCTAssertFalse(ScreenshotUpload.hostName("host:8080"))
        XCTAssertFalse(ScreenshotUpload.hostName("bucket example"))
        XCTAssertFalse(ScreenshotUpload.hostName("bucket?query=1"))
        XCTAssertFalse(ScreenshotUpload.hostName("域名"))
    }
}
