//
// UploadProviderCoordinatorTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T53 首个上传 Provider（Amazon S3）与上传协调器单元测试：
// - 规范请求逐字段断言（URL/路径编码/排序查询/头顺序/载荷摘要/
//   Authorization 结构）、固定日期下签名确定性与独立复算一致；
// - 成功终态与历史恰一次、历史失败仍成功、含糊失败未知三不变量
//   （DTO 构造 + schema const 双路）、403 拒绝不重试、5xx 不可用；
// - 凭据隔离与目的地策略拒绝：零签名、零发送；秘密不出现在任何
//   输出、日志形态与错误文本中（Authorization 签名原文除外）；
// - 签名日期经注入时钟（VirtualClock），传输经假实现记录请求：
//   无真实网络、无真实睡眠；结尾资源计数归零。
//

import CoreTypes
import CryptoKit
import Foundation
import PlatformServices
import PluginSDK
import ServiceContracts
import XCTest

// MARK: - 假传输与假历史

/// 假传输行为：以状态码回执或含糊失败模拟远端，不发起真实连接。
private enum FakeUploadBehavior: Sendable {
    case respond(statusCode: Int, headers: [String: String], objectIDIfKnown: String?)
    case fail(UploadAmbiguousFailure)
    case failCancelled
}

/// 记录请求的离线假传输：恰记录每次调用，绝不重试、绝不连网。
private actor FakeUploadTransport: UploadTransport {
    private let behavior: FakeUploadBehavior
    private var requests: [SignedUploadHTTPRequest] = []

    init(behavior: FakeUploadBehavior) {
        self.behavior = behavior
    }

    func send(_ request: SignedUploadHTTPRequest) async throws -> UploadTransportResponse {
        requests.append(request)
        switch behavior {
        case .respond(let statusCode, let headers, let objectIDIfKnown):
            return UploadTransportResponse(
                statusCode: statusCode, headers: headers, objectIDIfKnown: objectIDIfKnown)
        case .fail(let failure):
            throw failure
        case .failCancelled:
            throw CancellationError()
        }
    }

    func recordedRequests() -> [SignedUploadHTTPRequest] { requests }
    func callCount() -> Int { requests.count }
}

/// 可编程失败的假历史记录器：如实计数成功记账尝试。
private actor FakeHistoryRecorder: UploadHistoryRecording {
    private var shouldFail = false
    private var recordedResponses: [UploadSuccessResponse] = []
    private var attemptCount = 0

    func setShouldFail(_ value: Bool) { shouldFail = value }

    func record(_ response: UploadSuccessResponse) async throws {
        attemptCount += 1
        if shouldFail {
            throw PluginError.businessFailure("假历史存储写入失败")
        }
        recordedResponses.append(response)
    }

    func attempts() -> Int { attemptCount }
    func recorded() -> [UploadSuccessResponse] { recordedResponses }
}

/// 计数签名替身：包装真实提供者并统计签名步调用次数，用于断言
/// 「策略/凭据拒绝时零签名」。
private final class CountingUploadSigner: UploadRequestSigning, @unchecked Sendable {
    private let provider: AmazonS3UploadProvider
    private let lock = NSLock()
    private var signCount = 0

    init(provider: AmazonS3UploadProvider) {
        self.provider = provider
    }

    var configuration: AmazonS3UploadConfiguration { provider.configuration }

    func makeCanonicalRequest(
        request: UploadRequest,
        payload: Data,
        now: Date,
        queryItems: [AmazonS3QueryItem]
    ) throws -> AmazonS3CanonicalRequest {
        try provider.makeCanonicalRequest(
            request: request, payload: payload, now: now, queryItems: queryItems)
    }

    func sign(
        canonical: AmazonS3CanonicalRequest,
        credential: CredentialUse
    ) -> SignedUploadHTTPRequest {
        lock.lock()
        signCount += 1
        lock.unlock()
        return provider.sign(canonical: canonical, credential: credential)
    }

    func recordedSignCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return signCount
    }
}

// MARK: - 夹具

private enum UploadFixture {
    static let secret = "unit-test-secret-value-53"
    static let accessKeyID = "TESTACCESSKEYID53"
    static let bucket = "bucket-mactool-test"
    static let region = "us-east-1"
    static let host = "bucket-mactool-test.s3.us-east-1.amazonaws.com"
    static let accountRef = "cfg-amazon-s3-main"
    static let objectKey = "screenshots/2026-12-10/hello.png"
    /// 载荷 "test" 的 SHA-256 即冻结规范向量摘要。
    static let payload = Data("test".utf8)

    /// 固定签名时刻：2026-12-10T12:00:00Z。
    static let fixedNow: Date = {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(secondsFromGMT: 0)
        components.year = 2026
        components.month = 12
        components.day = 10
        components.hour = 12
        components.minute = 0
        components.second = 0
        return components.date!
    }()

    static func plugin(_ raw: String = "plugin.alpha") -> PluginID { try! PluginID(raw) }
    static func account(_ raw: String = "acct-main-1") -> PluginAccountID {
        try! PluginAccountID(raw)
    }

    static func reference(_ raw: String = "cred-s3-main") -> CredentialReference {
        try! CredentialReference(raw)
    }

    static func configuration(
        accountID: PluginAccountID? = nil
    ) -> AmazonS3UploadConfiguration {
        try! AmazonS3UploadConfiguration(
            bucket: bucket,
            region: region,
            accessKeyID: accessKeyID,
            credentialReference: reference(),
            pluginID: plugin(),
            accountID: accountID ?? account(),
            accountRef: accountRef
        )
    }

    static func request(
        objectKey: String = objectKey,
        mimeType: String? = "image/png",
        sha256: String? = UploadCanonicalVectors.canonicalSHA256,
        byteLength: Int64? = 4,
        accountRef: String = accountRef
    ) throws -> UploadRequest {
        try UploadRequest(
            resourceID: ResourceID("res-upload-1"),
            objectKey: objectKey,
            mimeType: mimeType,
            sha256: sha256,
            byteLength: byteLength,
            accountRef: accountRef
        )
    }

    /// 默认合法请求（夹具已知合法，与本文件既有 try! 夹具风格一致）。
    static var defaultRequest: UploadRequest { try! request() }

    static func storedVault() throws -> InMemoryCredentialVault {
        let vault = InMemoryCredentialVault()
        try vault.store(
            secret, reference: reference(), plugin: plugin(), account: account())
        return vault
    }

    static func provider(
        configuration: AmazonS3UploadConfiguration? = nil
    ) -> AmazonS3UploadProvider {
        AmazonS3UploadProvider(configuration: configuration ?? self.configuration())
    }

    static func credential(from vault: InMemoryCredentialVault) throws -> CredentialUse {
        try vault.resolve(reference(), plugin: plugin(), account: account())
    }
}

// MARK: - 测试

final class UploadProviderCoordinatorTests: XCTestCase {
    // MARK: 装配辅助

    private struct Rig {
        let coordinator: UploadCoordinator
        let transport: FakeUploadTransport
        let history: FakeHistoryRecorder
        let signer: CountingUploadSigner
        let vault: InMemoryCredentialVault
    }

    private func makeRig(
        behavior: FakeUploadBehavior,
        allowedHosts: [String] = [UploadFixture.host],
        configuration: AmazonS3UploadConfiguration? = nil,
        vault: InMemoryCredentialVault? = nil
    ) throws -> Rig {
        let transport = FakeUploadTransport(behavior: behavior)
        let history = FakeHistoryRecorder()
        let signer = CountingUploadSigner(
            provider: UploadFixture.provider(configuration: configuration))
        let resolvedVault = try vault ?? UploadFixture.storedVault()
        // 签名日期经注入虚拟时钟：固定时刻由 VirtualClock 读数换算。
        let clock = VirtualClock(
            startingAtMilliseconds: Int64(
                UploadFixture.fixedNow.timeIntervalSince1970 * 1000))
        let coordinator = UploadCoordinator(
            signer: signer,
            destinationPolicy: NetworkDestinationPolicy(allowedHosts: Set(allowedHosts)),
            credentialVault: resolvedVault,
            transport: transport,
            historyRecorder: history,
            now: { Date(timeIntervalSince1970: Double(clock.currentMilliseconds) / 1000) }
        )
        return Rig(
            coordinator: coordinator, transport: transport, history: history,
            signer: signer, vault: resolvedVault)
    }

    private func makeCounter() -> ResourceCounter {
        let counter = ResourceCounter()
        counter.acquire(.lease, identifier: "upload-coordinator")
        return counter
    }

    private func finish(
        _ counter: ResourceCounter,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        counter.release(.lease, identifier: "upload-coordinator")
        assertNoLeaks(counter, file: file, line: line)
    }

    private func captureError(
        _ body: () async throws -> UploadExecutionResult
    ) async -> Error? {
        do {
            _ = try await body()
            return nil
        } catch {
            return error
        }
    }

    private func assertPluginError(
        _ error: Error?,
        kind expectedKind: PlatformErrorKind,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let pluginError = error as? PluginError else {
            XCTFail(
                "应为 PluginError(\(expectedKind.rawValue))，实际：\(String(describing: error))",
                file: file, line: line)
            return
        }
        XCTAssertEqual(pluginError.kind, expectedKind, file: file, line: line)
        XCTAssertFalse(
            pluginError.description.contains(UploadFixture.secret),
            "错误文本不得含秘密", file: file, line: line)
        XCTAssertFalse(
            pluginError.message.contains(UploadFixture.secret),
            "错误消息不得含秘密", file: file, line: line)
    }

    private func assertSchemaAccepts<T: Encodable>(
        _ value: T, schema: JSONSchema,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let data = try JSONEncoder().encode(value)
        let json = try StrictJSON.parse(data)
        XCTAssertTrue(
            schema.accepts(json), "schema 应接受编码结果", file: file, line: line)
    }

    private func assertSchemaRejectsJSON(
        _ text: String, schema: JSONSchema,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let json = try StrictJSON.parse(text)
        XCTAssertFalse(schema.accepts(json), "schema 应拒绝：\(text)", file: file, line: line)
    }

    private func headerValue(
        _ name: String, in request: SignedUploadHTTPRequest
    ) -> String? {
        request.headers.first { $0.name == name }?.value
    }

    private func signatureValue(in authorization: String) -> String? {
        guard let range = authorization.range(of: "Signature=") else { return nil }
        return String(authorization[range.upperBound...])
    }

    /// 独立复算的 SigV4 签名（不调用提供者内部实现）。
    private func independentSignature(
        secret: String,
        amzDate: String,
        dateStamp: String,
        region: String,
        canonicalRequest: String
    ) -> String {
        func hmac(_ key: Data, _ message: String) -> Data {
            Data(HMAC<SHA256>.authenticationCode(
                for: Data(message.utf8), using: SymmetricKey(data: key)))
        }
        func hex(_ data: Data) -> String {
            data.map { String(format: "%02x", $0) }.joined()
        }
        let scope = "\(dateStamp)/\(region)/s3/aws4_request"
        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            scope,
            hex(Data(SHA256.hash(data: Data(canonicalRequest.utf8))))
        ].joined(separator: "\n")
        let kDate = hmac(Data("AWS4\(secret)".utf8), dateStamp)
        let kRegion = hmac(kDate, region)
        let kService = hmac(kRegion, "s3")
        let kSigning = hmac(kService, "aws4_request")
        return hex(hmac(kSigning, stringToSign))
    }

    // MARK: 规范请求与签名

    func testCanonicalRequestFields() throws {
        let provider = UploadFixture.provider()
        let request = try UploadFixture.request()
        let canonical = try provider.makeCanonicalRequest(
            request: request,
            payload: UploadFixture.payload,
            now: UploadFixture.fixedNow,
            queryItems: [
                AmazonS3QueryItem(name: "uploadId", value: "abc-123"),
                AmazonS3QueryItem(name: "partNumber", value: "1")
            ]
        )

        XCTAssertEqual(canonical.method, "PUT")
        XCTAssertEqual(canonical.host, UploadFixture.host)
        XCTAssertEqual(canonical.bucket, UploadFixture.bucket)
        XCTAssertEqual(canonical.objectKey, UploadFixture.objectKey)
        XCTAssertEqual(canonical.canonicalURI, "/screenshots/2026-12-10/hello.png")
        XCTAssertEqual(canonical.canonicalQueryString, "partNumber=1&uploadId=abc-123")
        XCTAssertEqual(
            canonical.accessURLString, "https://\(UploadFixture.host)/screenshots/2026-12-10/hello.png")
        XCTAssertEqual(
            canonical.urlString,
            "https://\(UploadFixture.host)/screenshots/2026-12-10/hello.png?partNumber=1&uploadId=abc-123")
        XCTAssertEqual(
            canonical.headerFields,
            [
                UploadHTTPHeaderField(name: "content-type", value: "image/png"),
                UploadHTTPHeaderField(name: "host", value: UploadFixture.host),
                UploadHTTPHeaderField(
                    name: "x-amz-content-sha256",
                    value: UploadCanonicalVectors.canonicalSHA256),
                UploadHTTPHeaderField(name: "x-amz-date", value: "20261210T120000Z")
            ])
        XCTAssertEqual(
            canonical.signedHeaders,
            ["content-type", "host", "x-amz-content-sha256", "x-amz-date"])
        XCTAssertEqual(
            canonical.signedHeadersString, "content-type;host;x-amz-content-sha256;x-amz-date")
        XCTAssertEqual(canonical.payloadSHA256, UploadCanonicalVectors.canonicalSHA256)
        XCTAssertEqual(canonical.payloadByteCount, 4)
        XCTAssertEqual(canonical.amzDate, "20261210T120000Z")
        XCTAssertEqual(canonical.dateStamp, "20261210")
        XCTAssertEqual(canonical.credentialScope, "20261210/us-east-1/s3/aws4_request")

        let expectedCanonicalRequest = [
            "PUT",
            "/screenshots/2026-12-10/hello.png",
            "partNumber=1&uploadId=abc-123",
            "content-type:image/png\n"
                + "host:\(UploadFixture.host)\n"
                + "x-amz-content-sha256:\(UploadCanonicalVectors.canonicalSHA256)\n"
                + "x-amz-date:20261210T120000Z\n",
            "content-type;host;x-amz-content-sha256;x-amz-date",
            UploadCanonicalVectors.canonicalSHA256
        ].joined(separator: "\n")
        XCTAssertEqual(canonical.canonicalRequest, expectedCanonicalRequest)
    }

    func testCanonicalRequestPathEncodingAndOptionalMIME() throws {
        let provider = UploadFixture.provider()

        let spaced = try UploadFixture.request(objectKey: "my screenshots/你好 world.png")
        let encoded = try provider.makeCanonicalRequest(
            request: spaced, payload: UploadFixture.payload, now: UploadFixture.fixedNow)
        XCTAssertEqual(
            encoded.canonicalURI, "/my%20screenshots/%E4%BD%A0%E5%A5%BD%20world.png")
        XCTAssertEqual(encoded.canonicalQueryString, "")

        let noMIME = try UploadFixture.request(mimeType: nil)
        let unsigned = try provider.makeCanonicalRequest(
            request: noMIME, payload: UploadFixture.payload, now: UploadFixture.fixedNow)
        XCTAssertEqual(
            unsigned.signedHeaders, ["host", "x-amz-content-sha256", "x-amz-date"])
        XCTAssertEqual(unsigned.headerFields.count, 3)
        XCTAssertFalse(unsigned.canonicalRequest.contains("content-type:"))
    }

    func testSignedRequestAuthorizationStructureAndSecretAbsence() throws {
        let vault = try UploadFixture.storedVault()
        let credential = try UploadFixture.credential(from: vault)
        let provider = UploadFixture.provider()
        let signed = try provider.makeSignedRequest(
            request: UploadFixture.defaultRequest,
            payload: UploadFixture.payload,
            credential: credential,
            now: UploadFixture.fixedNow
        )

        let authorization = try XCTUnwrap(headerValue("Authorization", in: signed))
        let expectedPrefix = "AWS4-HMAC-SHA256 "
            + "Credential=\(UploadFixture.accessKeyID)/20261210/us-east-1/s3/aws4_request, "
            + "SignedHeaders=content-type;host;x-amz-content-sha256;x-amz-date, Signature="
        XCTAssertTrue(authorization.hasPrefix(expectedPrefix))
        let signature = try XCTUnwrap(signatureValue(in: authorization))
        XCTAssertEqual(signature.count, 64)
        XCTAssertTrue(signature.allSatisfy { "0123456789abcdef".contains($0) })

        XCTAssertEqual(headerValue("Content-Type", in: signed), "image/png")
        XCTAssertEqual(headerValue("Host", in: signed), UploadFixture.host)
        XCTAssertEqual(headerValue("X-Amz-Date", in: signed), "20261210T120000Z")
        XCTAssertEqual(
            headerValue("X-Amz-Content-Sha256", in: signed),
            UploadCanonicalVectors.canonicalSHA256)
        XCTAssertEqual(signed.payload, UploadFixture.payload)
        XCTAssertEqual(signed.signedHeaders, [
            "content-type", "host", "x-amz-content-sha256", "x-amz-date"
        ])

        // 头顺序：签名头按序在前，Authorization 在末。
        XCTAssertEqual(signed.headers.last?.name, "Authorization")
        XCTAssertEqual(
            signed.headers.dropLast().map(\.name),
            ["Content-Type", "Host", "X-Amz-Content-Sha256", "X-Amz-Date"])

        // 秘密值不进入任何输出形态（Authorization 中的签名原文除外）。
        XCTAssertFalse(signed.description.contains(UploadFixture.secret))
        XCTAssertFalse(signed.description.contains(signature))
        XCTAssertFalse(signed.description.contains(UploadFixture.accessKeyID))
        XCTAssertFalse(
            signed.headers.map(\.value).joined(separator: "\n")
                .contains(UploadFixture.secret))
        XCTAssertFalse(signed.canonicalRequest.contains(UploadFixture.secret))
    }

    func testSignatureDeterministicAndIndependentlyRecomputed() throws {
        let vault = try UploadFixture.storedVault()
        let credential = try UploadFixture.credential(from: vault)
        let provider = UploadFixture.provider()
        let request = try UploadFixture.request()

        let first = try provider.makeSignedRequest(
            request: request, payload: UploadFixture.payload,
            credential: credential, now: UploadFixture.fixedNow)
        let second = try provider.makeSignedRequest(
            request: request, payload: UploadFixture.payload,
            credential: credential, now: UploadFixture.fixedNow)
        XCTAssertEqual(first, second, "同输入同日期必须同签名（确定性）")

        let independent = independentSignature(
            secret: UploadFixture.secret,
            amzDate: "20261210T120000Z",
            dateStamp: "20261210",
            region: UploadFixture.region,
            canonicalRequest: first.canonicalRequest
        )
        let authorization = try XCTUnwrap(headerValue("Authorization", in: first))
        XCTAssertEqual(signatureValue(in: authorization), independent)

        let later = try provider.makeSignedRequest(
            request: request, payload: UploadFixture.payload,
            credential: credential,
            now: UploadFixture.fixedNow.addingTimeInterval(60))
        let laterAuthorization = try XCTUnwrap(headerValue("Authorization", in: later))
        XCTAssertNotEqual(
            signatureValue(in: laterAuthorization), signatureValue(in: authorization),
            "注入日期变化必须改变签名")
    }

    func testConfigurationValidation() {
        XCTAssertThrowsError(try AmazonS3UploadConfiguration(
            bucket: "Bad_Bucket",
            region: UploadFixture.region,
            accessKeyID: UploadFixture.accessKeyID,
            credentialReference: UploadFixture.reference(),
            pluginID: UploadFixture.plugin(),
            accountID: UploadFixture.account(),
            accountRef: UploadFixture.accountRef
        )) { error in
            XCTAssertEqual((error as? PluginError)?.kind, .invalidState)
        }
        XCTAssertThrowsError(try AmazonS3UploadConfiguration(
            bucket: UploadFixture.bucket,
            region: "US EAST",
            accessKeyID: UploadFixture.accessKeyID,
            credentialReference: UploadFixture.reference(),
            pluginID: UploadFixture.plugin(),
            accountID: UploadFixture.account(),
            accountRef: UploadFixture.accountRef
        ))
    }

    // MARK: 成功终态与历史

    func testSuccessOutcomeAndHistoryRecordedExactlyOnce() async throws {
        let counter = makeCounter()
        let rig = try makeRig(behavior: .respond(
            statusCode: 200, headers: ["x-amz-version-id": "v42"], objectIDIfKnown: nil))

        let result = try await rig.coordinator.execute(
            request: UploadFixture.defaultRequest,
            payload: UploadFixture.payload,
            historyDedupeKey: "upload-op-53"
        )

        guard case .succeeded(let success) = result.outcome else {
            XCTFail("2xx 应合成 succeeded 终态")
            finish(counter)
            return
        }
        XCTAssertEqual(success.objectKey, UploadFixture.objectKey)
        XCTAssertEqual(success.objectID, "v42", "对象标识应取响应版本头")
        XCTAssertEqual(
            success.accessURL,
            "https://\(UploadFixture.host)/screenshots/2026-12-10/hello.png")
        XCTAssertEqual(success.sha256, UploadCanonicalVectors.canonicalSHA256)
        XCTAssertEqual(success.sideEffectOutcome, .committed)
        XCTAssertEqual(success.historyHint.dedupeKey, "upload-op-53")
        XCTAssertEqual(result.historyRecording, .recorded)
        XCTAssertEqual(result.successResponse, success)
        XCTAssertNil(result.unknownResponse)

        let requests = await rig.transport.recordedRequests()
        XCTAssertEqual(requests.count, 1, "传输调用恰一次")
        XCTAssertEqual(requests.first?.payload, UploadFixture.payload)
        XCTAssertNotNil(
            requests.first.flatMap { headerValue("Authorization", in: $0) })
        let t53Awaited21 = await rig.history.attempts()
        XCTAssertEqual(t53Awaited21, 1, "历史记账恰一次")
        let t53Awaited20 = await rig.history.recorded()
        XCTAssertEqual(t53Awaited20, [success])
        XCTAssertEqual(rig.signer.recordedSignCount(), 1)

        // 成功终态同时满足 DTO 构造与冻结 schema。
        try assertSchemaAccepts(success, schema: UploadServiceContract.successSchema)
        try assertSchemaAccepts(result.outcome, schema: UploadServiceContract.successSchema)
        XCTAssertFalse(String(describing: result).contains(UploadFixture.secret))

        finish(counter)
    }

    func testSuccessReceiptObjectIDPreferredOverHeader() async throws {
        let counter = makeCounter()
        defer { finish(counter) }
        let rig = try makeRig(behavior: .respond(
            statusCode: 201,
            headers: ["X-Amz-Version-Id": "v-header"],
            objectIDIfKnown: "receipt-object-1"))

        let result = try await rig.coordinator.execute(
            request: UploadFixture.defaultRequest,
            payload: UploadFixture.payload,
            historyDedupeKey: "upload-op-53"
        )
        XCTAssertEqual(result.successResponse?.objectID, "receipt-object-1")
        let t53Awaited19 = await rig.transport.callCount()
        XCTAssertEqual(t53Awaited19, 1)
        let t53Awaited18 = await rig.history.attempts()
        XCTAssertEqual(t53Awaited18, 1)
    }

    func testHistoryFailureDoesNotOverturnSuccess() async throws {
        let counter = makeCounter()
        defer { finish(counter) }
        let rig = try makeRig(behavior: .respond(
            statusCode: 200, headers: [:], objectIDIfKnown: "obj-1"))
        await rig.history.setShouldFail(true)

        let result = try await rig.coordinator.execute(
            request: UploadFixture.defaultRequest,
            payload: UploadFixture.payload,
            historyDedupeKey: "upload-op-53"
        )

        guard case .succeeded = result.outcome else {
            XCTFail("历史失败不得推翻已提交成功")
            return
        }
        XCTAssertEqual(
            result.historyRecording, .recordingFailed,
            "记账失败须单独标注类别，上传仍成功")
        let t53Awaited17 = await rig.history.attempts()
        XCTAssertEqual(t53Awaited17, 1, "记账尝试恰一次、不重试")
        let t53Awaited16 = await rig.transport.callCount()
        XCTAssertEqual(t53Awaited16, 1)
    }

    // MARK: 含糊失败未知终态

    func testAmbiguousFailuresMapToUnknownOutcome() async throws {
        let counter = makeCounter()
        defer { finish(counter) }
        let cases: [(FakeUploadBehavior, UploadUnknownReason)] = [
            (.fail(.connectionLost), .connectionLost),
            (.fail(.deadlineExceeded), .deadlineExceeded),
            (.fail(.cancelledAfterDispatch), .cancelledAfterDispatch),
            (.fail(.providerTimeout), .providerTimeout),
            (.failCancelled, .cancelledAfterDispatch)
        ]
        var lastUnknown: UploadUnknownResponse?
        for (behavior, expectedReason) in cases {
            let rig = try makeRig(behavior: behavior)
            let result = try await rig.coordinator.execute(
                request: UploadFixture.defaultRequest,
                payload: UploadFixture.payload,
                historyDedupeKey: "upload-op-53"
            )
            guard case .unknown(let unknown) = result.outcome else {
                XCTFail("含糊失败应为 unknown 终态（\(expectedReason.rawValue)）")
                continue
            }
            lastUnknown = unknown
            XCTAssertEqual(unknown.objectKey, UploadFixture.objectKey)
            XCTAssertEqual(unknown.unknownReason, expectedReason)
            XCTAssertEqual(unknown.sideEffectOutcome, .unknown)
            XCTAssertEqual(unknown.retryAdvice, .never)
            XCTAssertFalse(unknown.allowsAutomaticReplay)
            XCTAssertNil(unknown.remoteObjectIDIfKnown)
            XCTAssertNil(result.historyRecording)
            let t53Awaited15 = await rig.transport.callCount()
            XCTAssertEqual(t53Awaited15, 1, "含糊失败后绝不自动重放")
            let t53Awaited14 = await rig.history.attempts()
            XCTAssertEqual(t53Awaited14, 0, "未知终态不记历史")
        }

        // 三不变量双路：DTO 构造拒绝 + schema const 拒绝。
        XCTAssertThrowsError(try UploadUnknownResponse(
            objectKey: "a.png", unknownReason: .connectionLost,
            allowsAutomaticReplay: true))
        XCTAssertThrowsError(try UploadUnknownResponse(
            objectKey: "a.png", unknownReason: .connectionLost, retryAdvice: .safe))
        XCTAssertThrowsError(try UploadUnknownResponse(
            objectKey: "a.png", unknownReason: .connectionLost,
            sideEffectOutcome: .committed))
        try assertSchemaRejectsJSON(
            #"{"allowsAutomaticReplay":true,"objectKey":"a.png","retryAdvice":"never","sideEffectOutcome":"unknown","unknownReason":"connectionLost"}"#,
            schema: UploadServiceContract.unknownSchema)
        try assertSchemaRejectsJSON(
            #"{"allowsAutomaticReplay":false,"objectKey":"a.png","retryAdvice":"safe","sideEffectOutcome":"unknown","unknownReason":"connectionLost"}"#,
            schema: UploadServiceContract.unknownSchema)
        if let lastUnknown {
            try assertSchemaAccepts(lastUnknown, schema: UploadServiceContract.unknownSchema)
        }
    }

    // MARK: 明确拒绝与服务端错误

    func testExplicitRejection403StructuredFailureNoRetry() async throws {
        let counter = makeCounter()
        defer { finish(counter) }
        let rig = try makeRig(behavior: .respond(
            statusCode: 403, headers: [:], objectIDIfKnown: nil))

        let error = await captureError {
            try await rig.coordinator.execute(
                request: UploadFixture.defaultRequest,
                payload: UploadFixture.payload,
                historyDedupeKey: "upload-op-53")
        }
        assertPluginError(error, kind: .businessFailure)
        XCTAssertEqual((error as? PluginError)?.retry, .never)
        XCTAssertTrue(
            (error as? PluginError)?.outcome == SideEffectOutcome.none,
            "明确拒绝不合成未知终态")
        let t53Awaited13 = await rig.transport.callCount()
        XCTAssertEqual(t53Awaited13, 1, "403 后绝不重试")
        let t53Awaited12 = await rig.history.attempts()
        XCTAssertEqual(t53Awaited12, 0)
        XCTAssertEqual(rig.signer.recordedSignCount(), 1)
    }

    func testServerError53MapsToDependencyUnavailable() async throws {
        let counter = makeCounter()
        defer { finish(counter) }
        let rig = try makeRig(behavior: .respond(
            statusCode: 503, headers: [:], objectIDIfKnown: nil))

        let error = await captureError {
            try await rig.coordinator.execute(
                request: UploadFixture.defaultRequest,
                payload: UploadFixture.payload,
                historyDedupeKey: "upload-op-53")
        }
        assertPluginError(error, kind: .dependencyUnavailable)
        let t53Awaited11 = await rig.transport.callCount()
        XCTAssertEqual(t53Awaited11, 1, "5xx 后绝不自动重试")
        let t53Awaited10 = await rig.history.attempts()
        XCTAssertEqual(t53Awaited10, 0)
    }

    // MARK: 凭据与目的地隔离（零签名零发送）

    func testCredentialIsolationZeroSend() async throws {
        let counter = makeCounter()
        defer { finish(counter) }

        // 异账户取用：配置账户与凭据库条目不符。
        let mismatched = try makeRig(
            behavior: .respond(statusCode: 200, headers: [:], objectIDIfKnown: nil),
            configuration: UploadFixture.configuration(
                accountID: UploadFixture.account("acct-other")))
        let mismatchError = await captureError {
            try await mismatched.coordinator.execute(
                request: UploadFixture.defaultRequest,
                payload: UploadFixture.payload,
                historyDedupeKey: "upload-op-53")
        }
        assertPluginError(mismatchError, kind: .permissionDenied)
        XCTAssertEqual(mismatched.signer.recordedSignCount(), 0)
        let t53Awaited9 = await mismatched.transport.callCount()
        XCTAssertEqual(t53Awaited9, 0)
        let t53Awaited8 = await mismatched.history.attempts()
        XCTAssertEqual(t53Awaited8, 0)

        // 已撤销：存储后撤销再执行。
        let revokedVault = try UploadFixture.storedVault()
        XCTAssertTrue(revokedVault.revoke(
            UploadFixture.reference(),
            plugin: UploadFixture.plugin(),
            account: UploadFixture.account()))
        let revoked = try makeRig(
            behavior: .respond(statusCode: 200, headers: [:], objectIDIfKnown: nil),
            vault: revokedVault)
        let revokeError = await captureError {
            try await revoked.coordinator.execute(
                request: UploadFixture.defaultRequest,
                payload: UploadFixture.payload,
                historyDedupeKey: "upload-op-53")
        }
        assertPluginError(revokeError, kind: .permissionDenied)
        XCTAssertEqual(revoked.signer.recordedSignCount(), 0)
        let t53Awaited7 = await revoked.transport.callCount()
        XCTAssertEqual(t53Awaited7, 0)

        // 账户引用与提供者配置不符。
        let refRig = try makeRig(behavior: .respond(
            statusCode: 200, headers: [:], objectIDIfKnown: nil))
        let otherRefRequest = try UploadFixture.request(accountRef: "cfg-other")
        let refError = await captureError {
            try await refRig.coordinator.execute(
                request: otherRefRequest,
                payload: UploadFixture.payload,
                historyDedupeKey: "upload-op-53")
        }
        assertPluginError(refError, kind: .permissionDenied)
        XCTAssertEqual(refRig.signer.recordedSignCount(), 0)
        let t53Awaited6 = await refRig.transport.callCount()
        XCTAssertEqual(t53Awaited6, 0)
    }

    func testDestinationPolicyRejectionZeroSignZeroSend() async throws {
        let counter = makeCounter()
        defer { finish(counter) }
        let rig = try makeRig(
            behavior: .respond(statusCode: 200, headers: [:], objectIDIfKnown: nil),
            allowedHosts: ["unrelated.example.com"])

        let error = await captureError {
            try await rig.coordinator.execute(
                request: UploadFixture.defaultRequest,
                payload: UploadFixture.payload,
                historyDedupeKey: "upload-op-53")
        }
        assertPluginError(error, kind: .permissionDenied)
        XCTAssertEqual(rig.signer.recordedSignCount(), 0, "策略拒绝必须零签名")
        let t53Awaited5 = await rig.transport.callCount()
        XCTAssertEqual(t53Awaited5, 0, "策略拒绝必须零发送")
        let t53Awaited4 = await rig.history.attempts()
        XCTAssertEqual(t53Awaited4, 0)
    }

    func testPayloadMismatchRejectedBeforeSend() async throws {
        let counter = makeCounter()
        defer { finish(counter) }

        let byteRig = try makeRig(behavior: .respond(
            statusCode: 200, headers: [:], objectIDIfKnown: nil))
        let byteLengthRequest = try UploadFixture.request(byteLength: 999)
        let byteError = await captureError {
            try await byteRig.coordinator.execute(
                request: byteLengthRequest,
                payload: UploadFixture.payload,
                historyDedupeKey: "upload-op-53")
        }
        assertPluginError(byteError, kind: .invalidState)
        XCTAssertEqual(byteRig.signer.recordedSignCount(), 0)
        let t53Awaited3 = await byteRig.transport.callCount()
        XCTAssertEqual(t53Awaited3, 0)

        let shaRig = try makeRig(behavior: .respond(
            statusCode: 200, headers: [:], objectIDIfKnown: nil))
        let wrongSHARequest = try UploadFixture.request(
            sha256: String(repeating: "0", count: 64))
        let shaError = await captureError {
            try await shaRig.coordinator.execute(
                request: wrongSHARequest,
                payload: UploadFixture.payload,
                historyDedupeKey: "upload-op-53")
        }
        assertPluginError(shaError, kind: .invalidState)
        XCTAssertEqual(shaRig.signer.recordedSignCount(), 0)
        let t53Awaited2 = await shaRig.transport.callCount()
        XCTAssertEqual(t53Awaited2, 0)
    }

    func testInvalidHistoryDedupeKeyRejectedBeforeSend() async throws {
        let counter = makeCounter()
        defer { finish(counter) }
        let rig = try makeRig(behavior: .respond(
            statusCode: 200, headers: [:], objectIDIfKnown: nil))

        let error = await captureError {
            try await rig.coordinator.execute(
                request: UploadFixture.defaultRequest,
                payload: UploadFixture.payload,
                historyDedupeKey: "a/b")
        }
        XCTAssertEqual(error as? UploadContractError, .invalidHistoryDedupeKey("a/b"))
        XCTAssertEqual(rig.signer.recordedSignCount(), 0)
        let t53Awaited1 = await rig.transport.callCount()
        XCTAssertEqual(t53Awaited1, 0)
    }

    // MARK: 目录身份与秘密扫查

    func testFrozenCatalogIdentityForAmazonS3() {
        guard let entry = FrozenServiceProviderList.frozen.firstBatchEntries
            .first(where: { $0.deliveryTaskID == "T53" })
        else {
            XCTFail("冻结目录应含 T53 首批条目")
            return
        }
        XCTAssertEqual(entry.providerID.rawValue, "mactool.provider.upload.amazon-s3")
        XCTAssertEqual(entry.providerID, AmazonS3UploadProvider.providerID)
        XCTAssertEqual(entry.deliveryPhase, .firstBatch)
        XCTAssertEqual(entry.contractID, UploadServiceContract.contractID)
        XCTAssertEqual(entry.isLocalFirst, false)
        XCTAssertEqual(
            entry.declaredCapabilities, AmazonS3UploadProvider.declaredCapabilities)
        XCTAssertEqual(
            Set(entry.declaredCapabilities.map(\.rawValue)),
            ["network.egress", "storage.write"])
    }

    func testSecretNeverAppearsInOutputs() async throws {
        let counter = makeCounter()
        defer { finish(counter) }
        let vault = try UploadFixture.storedVault()
        let credential = try UploadFixture.credential(from: vault)
        let signed = try UploadFixture.provider().makeSignedRequest(
            request: UploadFixture.defaultRequest,
            payload: UploadFixture.payload,
            credential: credential,
            now: UploadFixture.fixedNow)
        XCTAssertFalse(signed.description.contains(UploadFixture.secret))

        let rig = try makeRig(behavior: .respond(
            statusCode: 200, headers: [:], objectIDIfKnown: "obj-1"))
        let result = try await rig.coordinator.execute(
            request: UploadFixture.defaultRequest,
            payload: UploadFixture.payload,
            historyDedupeKey: "upload-op-53")
        XCTAssertFalse(String(describing: result).contains(UploadFixture.secret))
        XCTAssertFalse(String(describing: result.outcome).contains(UploadFixture.secret))

        let rejected = try makeRig(behavior: .respond(
            statusCode: 403, headers: [:], objectIDIfKnown: nil))
        let error = await captureError {
            try await rejected.coordinator.execute(
                request: UploadFixture.defaultRequest,
                payload: UploadFixture.payload,
                historyDedupeKey: "upload-op-53")
        }
        XCTAssertFalse(
            String(describing: error).contains(UploadFixture.secret))
    }
}
