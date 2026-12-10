//
// ProviderDirectoryConformanceTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T55 扩展 Provider 目录一致性测试（目录驱动循环）：
// - 目录完整性：17 条无缺失无重复、与冻结目录条目 ID 集合全等、
//   本地优先恰为目录所标集合（扩展批次仅 Ollama）、构建期拒绝
//   缺映射/重复/首批重复定义/本地优先漂移；
// - 逐条一致性：17 条扩展提供方逐条断言可解析定义、认证样式
//   注入点正确（需凭据样式假凭据库取用恰一次、无认证本地零
//   取用；秘密只出现在指定头/查询注入点，不出现在正文、其他
//   头、请求描述与全部错误文本中）、罐头成功响应映射为通过冻结
//   schema 校验的契约响应、传输恰调用一次；
// - 每族至少两条全形态请求断言（端点路径/认证头名/查询形态）；
// - 错误矩阵逐族覆盖：HTTP 5xx、畸形响应、取消——分类令牌与
//   T51/T52/T53 口径一致，并断言取消与失败后不重试（调用计数）；
// - 全部经假传输与假凭据库，无真实网络、无真实等待；
//   结尾资源计数归零。
//

import CoreTypes
import Foundation
import PlatformServices
import PluginSDK
import ServiceContracts
import XCTest

// MARK: - 假传输与假凭据库

/// 假传输行为：状态码回执、含糊失败或取消，不发起真实连接。
private enum T55FakeBehavior: Sendable {
    case respond(ProviderDirectoryHTTPResponse)
    case fail(ProviderDirectoryTransportFailure)
    case failCancelled
}

/// 记录请求并回放罐头响应的离线假传输（actor 保证异步安全）。
private actor T55FakeTransport: ProviderDirectoryHTTPTransport {
    private let behavior: T55FakeBehavior
    private var requests: [ProviderDirectoryHTTPRequest] = []

    init(behavior: T55FakeBehavior) {
        self.behavior = behavior
    }

    func send(_ request: ProviderDirectoryHTTPRequest) async throws -> ProviderDirectoryHTTPResponse {
        requests.append(request)
        switch behavior {
        case .respond(let response):
            return response
        case .fail(let failure):
            throw failure
        case .failCancelled:
            throw CancellationError()
        }
    }

    func recordedRequests() -> [ProviderDirectoryHTTPRequest] { requests }
    func callCount() -> Int { requests.count }
}

/// 计数凭据库包装：委托内存凭据库并精确计数 resolve 取用次数。
private final class T55CountingCredentialVault: CredentialVaultProtocol, @unchecked Sendable {
    private let inner = InMemoryCredentialVault()
    private let lock = NSLock()
    private var resolveCount = 0

    func store(
        _ secret: String,
        reference: CredentialReference,
        plugin: PluginID,
        account: PluginAccountID
    ) throws {
        try inner.store(secret, reference: reference, plugin: plugin, account: account)
    }

    func resolve(
        _ reference: CredentialReference,
        plugin: PluginID,
        account: PluginAccountID
    ) throws -> CredentialUse {
        lock.lock()
        resolveCount += 1
        lock.unlock()
        return try inner.resolve(reference, plugin: plugin, account: account)
    }

    @discardableResult
    func revoke(
        _ reference: CredentialReference,
        plugin: PluginID,
        account: PluginAccountID
    ) -> Bool {
        inner.revoke(reference, plugin: plugin, account: account)
    }

    func redactedSummary() -> String { inner.redactedSummary() }

    func recordedResolveCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return resolveCount
    }
}

// MARK: - 夹具

private enum T55Fixture {
    static let secret = "t55-fake-secret-do-not-leak"
    static let accessKeyID = "T55ACCESSKEYID"
    static let accountRef = "cfg-t55-upload"
    static let pluginRaw = "plugin.t55"
    static let accountRaw = "acct-t55-main"
    static let referenceRaw = "cred-t55-main"

    static func plugin() -> PluginID { try! PluginID(pluginRaw) }
    static func account() -> PluginAccountID { try! PluginAccountID(accountRaw) }
    static func reference() -> CredentialReference { try! CredentialReference(referenceRaw) }

    static func makeVault() throws -> T55CountingCredentialVault {
        let vault = T55CountingCredentialVault()
        try vault.store(secret, reference: reference(), plugin: plugin(), account: account())
        return vault
    }

    static func configuration(
        definition: ProviderDirectoryDefinition,
        endpointOverride: String? = nil
    ) -> ProviderDirectoryRemoteConfiguration {
        ProviderDirectoryRemoteConfiguration(
            endpointOverride: endpointOverride,
            credentialReference: reference(),
            pluginID: plugin(),
            accountID: account(),
            accessKeyID: accessKeyID,
            accountRef: definition.family == .upload ? accountRef : nil
        )
    }

    static func host(of urlString: String) -> String {
        URL(string: urlString)?.host ?? ""
    }

    static func policy(for definition: ProviderDirectoryDefinition) -> NetworkDestinationPolicy {
        NetworkDestinationPolicy(allowedHosts: Set([host(of: definition.defaultEndpoint)]))
    }

    // 罐头成功响应（全族最小形态，见生产定义文件注释）。
    static let ocrCannedBody = Data(
        #"{"lines":[{"text":"你好","x":0.125,"y":0.375,"width":0.25,"height":0.125,"confidence":0.9},{"text":"世界","x":0.25,"y":0.625,"width":0.5,"height":0.125,"confidence":0.8}],"detectedLanguages":["zh-Hans"]}"#
            .utf8)
    static let translationCannedBody = Data(
        #"{"translatedText":"你好，世界。","detectedSourceLanguage":"en","finishReason":"stop"}"#.utf8)
    static let uploadObjectID = "t55-object-1"
    static var uploadCannedBody: Data {
        Data(
            #"{"objectID":"t55-object-1","accessURL":"https://access.example.invalid/t55-object-1","sha256":"\#(UploadCanonicalVectors.canonicalSHA256)"}"#
                .utf8)
    }

    static let uploadPayload = Data("test".utf8)
    static let uploadObjectKey = "screenshots/2026-12-10/hello.png"
}

// MARK: - 测试

final class ProviderDirectoryConformanceTests: XCTestCase {
    // MARK: 装配辅助

    private struct Rig {
        let transport: T55FakeTransport
        let vault: T55CountingCredentialVault
        let executor: ProviderDirectoryRemoteExecutor
        let configuration: ProviderDirectoryRemoteConfiguration
    }

    private func makeRig(
        definition: ProviderDirectoryDefinition,
        behavior: T55FakeBehavior,
        allowedHosts: [String]? = nil,
        endpointOverride: String? = nil
    ) throws -> Rig {
        let transport = T55FakeTransport(behavior: behavior)
        let vault = try T55Fixture.makeVault()
        let configuration = T55Fixture.configuration(
            definition: definition, endpointOverride: endpointOverride)
        let executor = ProviderDirectoryRemoteExecutor(
            transport: transport,
            credentialVault: vault,
            destinationPolicy: NetworkDestinationPolicy(
                allowedHosts: Set(
                    allowedHosts ?? [T55Fixture.host(of: definition.defaultEndpoint)])))
        return Rig(
            transport: transport, vault: vault, executor: executor, configuration: configuration)
    }

    private func makeContext(
        operationIDRaw: String = "op-t55"
    ) throws -> StaticOperationContext {
        try OperationContextFixture.makeContext(operationIDRaw: operationIDRaw)
    }

    private func definitionByRaw(_ raw: String) throws -> ProviderDirectoryDefinition {
        try XCTUnwrap(
            ProviderDirectory.frozenExtension.definition(providerID: try ProviderID(raw)),
            "扩展目录应含 \(raw)")
    }

    private func headerValue(
        _ name: String, in request: ProviderDirectoryHTTPRequest
    ) -> String? {
        request.headers.first { $0.name == name }?.value
    }

    private func bodyString(_ request: ProviderDirectoryHTTPRequest) -> String {
        String(decoding: request.body, as: UTF8.self)
    }

    private func bodyJSON(_ request: ProviderDirectoryHTTPRequest) throws -> JSONValue {
        try StrictJSON.parse(request.body)
    }

    private func stringValue(_ value: JSONValue?) -> String? {
        guard let value, case .string(let text) = value else { return nil }
        return text
    }

    private func arrayValue(_ value: JSONValue?) -> [JSONValue] {
        guard let value, case .array(let items) = value else { return [] }
        return items
    }

    private func assertSchemaAccepts<T: Encodable>(
        _ value: T, schema: JSONSchema,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let data = try JSONEncoder().encode(value)
        let json = try JSONDecoder().decode(JSONValue.self, from: data)
        XCTAssertTrue(
            schema.validate(json).isEmpty,
            "响应应通过冻结 schema，失败：\(schema.validate(json))", file: file, line: line)
    }

    /// 认证注入点断言：取用次数、锁定头/查询、秘密不外溢。
    private func assertAuthInjection(
        definition: ProviderDirectoryDefinition,
        request: ProviderDirectoryHTTPRequest,
        resolveCount: Int,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let secret = T55Fixture.secret
        XCTAssertFalse(
            request.description.contains(secret), "请求描述不得含秘密", file: file, line: line)
        XCTAssertFalse(
            bodyString(request).contains(secret), "请求正文不得含秘密", file: file, line: line)
        func otherHeadersContainSecret(except name: String?) -> Bool {
            request.headers
                .filter { $0.name != name }
                .map(\.value)
                .joined(separator: "\n")
                .contains(secret)
        }
        switch definition.authStyle {
        case .noneLocal:
            XCTAssertEqual(resolveCount, 0, "无认证样式必须零取用", file: file, line: line)
            XCTAssertFalse(otherHeadersContainSecret(except: nil), file: file, line: line)
            XCTAssertFalse(request.urlString.contains(secret), file: file, line: line)
        case .headerAPIKey:
            let name = definition.authHeaderName!
            XCTAssertEqual(resolveCount, 1, "须恰取用一次", file: file, line: line)
            XCTAssertEqual(headerValue(name, in: request), secret, file: file, line: line)
            XCTAssertFalse(otherHeadersContainSecret(except: name), file: file, line: line)
            XCTAssertFalse(request.urlString.contains(secret), file: file, line: line)
        case .bearer:
            XCTAssertEqual(resolveCount, 1, "须恰取用一次", file: file, line: line)
            XCTAssertEqual(
                headerValue("Authorization", in: request), "Bearer \(secret)",
                file: file, line: line)
            XCTAssertFalse(
                otherHeadersContainSecret(except: "Authorization"), file: file, line: line)
            XCTAssertFalse(request.urlString.contains(secret), file: file, line: line)
        case .queryToken:
            let queryName = definition.authQueryName!
            XCTAssertEqual(resolveCount, 1, "须恰取用一次", file: file, line: line)
            let items = URLComponents(string: request.urlString)?.queryItems ?? []
            XCTAssertTrue(
                items.contains { $0.name == queryName && $0.value == secret },
                "查询注入点应为 \(queryName)", file: file, line: line)
            XCTAssertFalse(otherHeadersContainSecret(except: nil), file: file, line: line)
        case .signatureV4Family:
            XCTAssertEqual(resolveCount, 1, "须恰取用一次", file: file, line: line)
            let authorization = headerValue("Authorization", in: request) ?? ""
            XCTAssertTrue(
                authorization.hasPrefix("AWS4-HMAC-SHA256 Credential="),
                "SigV4 头形态不符：\(authorization)", file: file, line: line)
            XCTAssertFalse(
                authorization.contains(secret), "原始秘密不得进入签名头", file: file, line: line)
            XCTAssertFalse(otherHeadersContainSecret(except: "Authorization"), file: file, line: line)
            XCTAssertFalse(request.urlString.contains(secret), file: file, line: line)
        }
    }

    private func assertNoSecretInError(
        _ error: Error?, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertFalse(
            String(describing: error).contains(T55Fixture.secret),
            "错误文本不得含秘密：\(String(describing: error))", file: file, line: line)
        let pluginError = error as? PluginError
        XCTAssertFalse(
            pluginError?.message.contains(T55Fixture.secret) ?? true,
            "错误消息不得含秘密", file: file, line: line)
    }

    private func capturePluginError(
        _ body: () async throws -> Void
    ) async -> Error? {
        do {
            try await body()
            return nil
        } catch {
            return error
        }
    }

    private func copyDefinition(
        _ definition: ProviderDirectoryDefinition,
        providerID: ProviderID? = nil,
        isLocalFirst: Bool? = nil,
        deliveryTaskID: String? = nil
    ) -> ProviderDirectoryDefinition {
        ProviderDirectoryDefinition(
            providerID: providerID ?? definition.providerID,
            family: definition.family,
            contractID: definition.contractID,
            deliveryTaskID: deliveryTaskID ?? definition.deliveryTaskID,
            isLocalFirst: isLocalFirst ?? definition.isLocalFirst,
            defaultEndpoint: definition.defaultEndpoint,
            authStyle: definition.authStyle,
            authHeaderName: definition.authHeaderName,
            authQueryName: definition.authQueryName,
            httpMethod: definition.httpMethod,
            endpointPathSuffix: definition.endpointPathSuffix,
            requestMappingID: definition.requestMappingID,
            responseMappingID: definition.responseMappingID,
            responseLinesKey: definition.responseLinesKey,
            responseTextKey: definition.responseTextKey)
    }

    // MARK: 目录完整性与构建校验

    func testDirectoryCompleteness() throws {
        let directory = ProviderDirectory.frozenExtension
        let catalog = FrozenServiceProviderList.frozen

        // 17 条：无缺失、无重复；与目录条目 ID 集合全等。
        XCTAssertEqual(directory.count, 17)
        XCTAssertEqual(Set(directory.definitions.map(\.providerID)).count, 17)
        XCTAssertEqual(
            directory.providerIDs, Set(catalog.extensionEntries.map(\.providerID)))
        XCTAssertTrue(
            Set(catalog.firstBatchEntries.map(\.providerID))
                .isDisjoint(with: directory.providerIDs),
            "首批 3 条不得被重复定义")

        // 确定性排序：ProviderID 原文序。
        let rawIDs = directory.definitions.map(\.providerID.rawValue)
        XCTAssertEqual(rawIDs, rawIDs.sorted())

        // 三族计数与契约。
        XCTAssertEqual(directory.definitions(for: .ocr).count, 7)
        XCTAssertEqual(directory.definitions(for: .translation).count, 6)
        XCTAssertEqual(directory.definitions(for: .upload).count, 4)
        for definition in directory.definitions {
            XCTAssertEqual(definition.family.contractID, definition.contractID, definition.providerID.rawValue)
        }

        // 本地优先恰为目录所标集合（扩展批次仅 Ollama）。
        XCTAssertEqual(
            directory.definitions.filter(\.isLocalFirst).map(\.providerID.rawValue),
            ["mactool.provider.ocr.ollama"])
        XCTAssertEqual(
            Set(directory.definitions.filter(\.isLocalFirst).map(\.providerID)),
            Set(catalog.extensionEntries.filter(\.isLocalFirst).map(\.providerID)))

        // 逐条与目录条目全字段一致。
        for entry in catalog.extensionEntries {
            let definition = try XCTUnwrap(directory.definition(providerID: entry.providerID))
            XCTAssertEqual(definition.contractID, entry.contractID, entry.providerID.rawValue)
            XCTAssertEqual(definition.isLocalFirst, entry.isLocalFirst, entry.providerID.rawValue)
            XCTAssertEqual(
                definition.defaultEndpoint, entry.testAccountFixtureGuide.fakeEndpoint,
                entry.providerID.rawValue)
            XCTAssertEqual(
                definition.deliveryTaskID, entry.deliveryTaskID, entry.providerID.rawValue)
            XCTAssertFalse(definition.requestMappingID.isEmpty)
            XCTAssertFalse(definition.responseMappingID.isEmpty)
        }
    }

    func testDirectoryBuildValidationRejectsBadTables() throws {
        let directory = ProviderDirectory.frozenExtension
        let baiduID = "mactool.provider.ocr.baidu"

        // 缺映射：移除一条 → 构建失败指向该条目。
        var missing = directory.definitions
        let removedIndex = try XCTUnwrap(
            missing.firstIndex { $0.providerID.rawValue == baiduID })
        missing.remove(at: removedIndex)
        XCTAssertThrowsError(try ProviderDirectory.build(definitions: missing)) { error in
            XCTAssertEqual(error as? ProviderDirectoryError, .missingDefinition(baiduID))
        }

        // 重复定义。
        let duplicated = directory.definitions + [directory.definitions[0]]
        XCTAssertThrowsError(try ProviderDirectory.build(definitions: duplicated)) { error in
            XCTAssertEqual(
                error as? ProviderDirectoryError,
                .duplicateDefinition(directory.definitions[0].providerID.rawValue))
        }

        // 首批条目重复定义。
        let firstBatchCopy = copyDefinition(
            directory.definitions[0],
            providerID: try ProviderID("mactool.provider.ocr.apple-vision"),
            isLocalFirst: true, deliveryTaskID: "T51")
        XCTAssertThrowsError(
            try ProviderDirectory.build(
                definitions: directory.definitions + [firstBatchCopy])
        ) { error in
            XCTAssertEqual(
                error as? ProviderDirectoryError,
                .firstBatchDefinitionDuplicated("mactool.provider.ocr.apple-vision"))
        }

        // 本地优先漂移。
        var drifted = directory.definitions
        let baiduIndex = try XCTUnwrap(drifted.firstIndex { $0.providerID.rawValue == baiduID })
        drifted[baiduIndex] = copyDefinition(drifted[baiduIndex], isLocalFirst: true)
        XCTAssertThrowsError(try ProviderDirectory.build(definitions: drifted)) { error in
            XCTAssertEqual(error as? ProviderDirectoryError, .localFirstMismatch(baiduID))
        }
    }

    // MARK: 逐条一致性循环（17 条）

    func testAllExtensionProvidersConformance() async throws {
        let directory = ProviderDirectory.frozenExtension
        XCTAssertEqual(directory.count, 17)
        for definition in directory.definitions {
            switch definition.family {
            case .ocr:
                try await assertOCRConformance(definition)
            case .translation:
                try await assertTranslationConformance(definition)
            case .upload:
                try await assertUploadConformance(definition)
            }
        }
    }

    private func assertOCRConformance(_ definition: ProviderDirectoryDefinition) async throws {
        let rig = try makeRig(
            definition: definition,
            behavior: .respond(ProviderDirectoryHTTPResponse(
                statusCode: 200, headers: [:], body: T55Fixture.ocrCannedBody)))
        let provider = try ProviderDirectoryOCRProvider(
            definition: definition, configuration: rig.configuration, executor: rig.executor)
        let request = try OCRRecognizeRequest(
            resourceID: ResourceID("res-t55-ocr"),
            pixelWidth: 4000, pixelHeight: 3000,
            orientation: .up, coordinateSpace: .normalizedTopLeft,
            preferredLanguages: ["zh-Hans"], recognitionMode: .accurate)
        let response = try await provider.invoke(request, context: try makeContext())

        XCTAssertEqual(response.blocks.count, 1, definition.providerID.rawValue)
        XCTAssertEqual(response.plainText, "你好\n世界")
        XCTAssertEqual(response.detectedLanguages, ["zh-Hans"])
        let block = try XCTUnwrap(response.blocks.first)
        XCTAssertEqual(block.confidence, 0.8)
        XCTAssertEqual(block.lines.first?.boundingBox.x ?? -1, 0.125, accuracy: 1e-9)
        XCTAssertEqual(block.lines.first?.boundingBox.y ?? -1, 0.375, accuracy: 1e-9)
        try assertSchemaAccepts(response, schema: OCRServiceContract.responseSchema)

        let recorded = await rig.transport.recordedRequests()
        XCTAssertEqual(recorded.count, 1, "传输恰一次：\(definition.providerID.rawValue)")
        let sent = try XCTUnwrap(recorded.first)
        XCTAssertEqual(sent.providerID, definition.providerID)
        XCTAssertEqual(sent.method, "POST")
        XCTAssertTrue(
            bodyString(sent).contains("res-t55-ocr"),
            "请求正文应携带资源句柄原文：\(definition.providerID.rawValue)")
        assertAuthInjection(
            definition: definition, request: sent,
            resolveCount: rig.vault.recordedResolveCount())
    }

    private func assertTranslationConformance(_ definition: ProviderDirectoryDefinition) async throws {
        let rig = try makeRig(
            definition: definition,
            behavior: .respond(ProviderDirectoryHTTPResponse(
                statusCode: 200, headers: [:], body: T55Fixture.translationCannedBody)))
        let provider = try ProviderDirectoryTranslationProvider(
            definition: definition, configuration: rig.configuration, executor: rig.executor)
        let request = try TranslationRequest(
            sourceText: "Hello, world.", targetLanguage: "zh")
        let response = try await provider.invoke(request, context: try makeContext())

        XCTAssertEqual(response.translatedText, "你好，世界。", definition.providerID.rawValue)
        XCTAssertEqual(response.completionStatus, .completed)
        XCTAssertEqual(response.detectedSourceLanguage, "en")
        XCTAssertEqual(response.lastSeq, 1)
        try assertSchemaAccepts(response, schema: TranslationServiceContract.responseSchema)

        let recorded = await rig.transport.recordedRequests()
        XCTAssertEqual(recorded.count, 1, "传输恰一次：\(definition.providerID.rawValue)")
        let sent = try XCTUnwrap(recorded.first)
        XCTAssertEqual(sent.providerID, definition.providerID)
        XCTAssertEqual(sent.method, "POST")
        XCTAssertTrue(
            bodyString(sent).contains("Hello, world."),
            "请求正文应携带源文本：\(definition.providerID.rawValue)")
        assertAuthInjection(
            definition: definition, request: sent,
            resolveCount: rig.vault.recordedResolveCount())
    }

    private func assertUploadConformance(_ definition: ProviderDirectoryDefinition) async throws {
        let rig = try makeRig(
            definition: definition,
            behavior: .respond(ProviderDirectoryHTTPResponse(
                statusCode: 200, headers: [:], body: T55Fixture.uploadCannedBody)))
        let provider = try ProviderDirectoryUploadProvider(
            definition: definition, configuration: rig.configuration, executor: rig.executor)
        let request = try UploadRequest(
            resourceID: ResourceID("res-t55-upload"),
            objectKey: T55Fixture.uploadObjectKey,
            mimeType: "image/png",
            sha256: UploadCanonicalVectors.canonicalSHA256,
            byteLength: 4,
            accountRef: T55Fixture.accountRef)
        let outcome = try await provider.execute(
            request: request,
            payload: T55Fixture.uploadPayload,
            historyDedupeKey: "upload-t55-\(definition.deliveryTaskID)")

        guard case .succeeded(let success) = outcome else {
            return XCTFail("2xx 应为 succeeded：\(definition.providerID.rawValue)")
        }
        XCTAssertEqual(success.objectKey, T55Fixture.uploadObjectKey)
        XCTAssertEqual(success.objectID, T55Fixture.uploadObjectID)
        XCTAssertEqual(success.sha256, UploadCanonicalVectors.canonicalSHA256)
        XCTAssertEqual(success.sideEffectOutcome, .committed)
        try assertSchemaAccepts(success, schema: UploadServiceContract.successSchema)

        let recorded = await rig.transport.recordedRequests()
        XCTAssertEqual(recorded.count, 1, "传输恰一次：\(definition.providerID.rawValue)")
        let sent = try XCTUnwrap(recorded.first)
        XCTAssertEqual(sent.providerID, definition.providerID)
        XCTAssertEqual(sent.method, "PUT")
        XCTAssertEqual(sent.body, T55Fixture.uploadPayload)
        XCTAssertTrue(
            sent.urlString.contains(T55Fixture.uploadObjectKey),
            "URL 应含对象键：\(sent.urlString)")
        XCTAssertEqual(
            sent.host, T55Fixture.host(of: definition.defaultEndpoint))
        assertAuthInjection(
            definition: definition, request: sent,
            resolveCount: rig.vault.recordedResolveCount())
    }

    // MARK: 全形态请求断言（每族至少两条）

    func testOCRFullRequestShapes() async throws {
        // 百度：查询令牌形态。
        do {
            let definition = try definitionByRaw("mactool.provider.ocr.baidu")
            let rig = try makeRig(
                definition: definition,
                behavior: .respond(ProviderDirectoryHTTPResponse(
                    statusCode: 200, headers: [:], body: T55Fixture.ocrCannedBody)))
            let provider = try ProviderDirectoryOCRProvider(
                providerID: definition.providerID, directory: .frozenExtension,
                configuration: rig.configuration, executor: rig.executor)
            let request = try OCRRecognizeRequest(
                resourceID: ResourceID("res-t55-baidu"),
                pixelWidth: 4000, pixelHeight: 3000,
                orientation: .up, coordinateSpace: .normalizedTopLeft,
                preferredLanguages: ["zh-Hans"])
            _ = try await provider.invoke(request, context: try makeContext())
            let recordedRequestsNow = await rig.transport.recordedRequests()
            let sent = try XCTUnwrap(recordedRequestsNow.first)
            XCTAssertEqual(sent.method, "POST")
            XCTAssertEqual(sent.host, "ocr-baidu.example.invalid")
            XCTAssertEqual(sent.path, "/v1/ocr")
            let items = URLComponents(string: sent.urlString)?.queryItems ?? []
            XCTAssertTrue(items.contains { $0.name == "access_token" && $0.value == T55Fixture.secret })
            XCTAssertNil(headerValue("Authorization", in: sent))
            let body = try bodyJSON(sent)
            XCTAssertEqual(stringValue(body["image"]), "res-t55-baidu")
            XCTAssertEqual(stringValue(body["language_type"]), "zh-Hans")
        }
        // Google Vision：头密钥 + 嵌套请求形态。
        do {
            let definition = try definitionByRaw("mactool.provider.ocr.google-vision")
            let rig = try makeRig(
                definition: definition,
                behavior: .respond(ProviderDirectoryHTTPResponse(
                    statusCode: 200, headers: [:], body: T55Fixture.ocrCannedBody)))
            let provider = try ProviderDirectoryOCRProvider(
                definition: definition, configuration: rig.configuration, executor: rig.executor)
            let request = try OCRRecognizeRequest(
                resourceID: ResourceID("res-t55-google"),
                pixelWidth: 4000, pixelHeight: 3000,
                orientation: .up, coordinateSpace: .normalizedTopLeft,
                preferredLanguages: ["en"])
            _ = try await provider.invoke(request, context: try makeContext())
            let recordedRequestsNow = await rig.transport.recordedRequests()
            let sent = try XCTUnwrap(recordedRequestsNow.first)
            XCTAssertEqual(sent.path, "/v1/images:annotate")
            XCTAssertEqual(headerValue("x-goog-api-key", in: sent), T55Fixture.secret)
            let body = try bodyJSON(sent)
            let requests = arrayValue(body["requests"])
            let firstRequest = try XCTUnwrap(requests.first)
            let features = arrayValue(firstRequest["features"])
            XCTAssertEqual(stringValue(features.first?["type"]), "TEXT_DETECTION")
            XCTAssertEqual(
                stringValue(firstRequest["image"]?["contentRef"]), "res-t55-google")
        }
        // Ollama：环回完整端点、无认证、零取用。
        do {
            let definition = try definitionByRaw("mactool.provider.ocr.ollama")
            let rig = try makeRig(
                definition: definition,
                behavior: .respond(ProviderDirectoryHTTPResponse(
                    statusCode: 200, headers: [:], body: T55Fixture.ocrCannedBody)))
            let provider = try ProviderDirectoryOCRProvider(
                definition: definition, configuration: rig.configuration, executor: rig.executor)
            _ = try await provider.invoke(
                try OCRRecognizeRequest(
                    resourceID: ResourceID("res-t55-ollama"),
                    pixelWidth: 4000, pixelHeight: 3000,
                    orientation: .up, coordinateSpace: .normalizedTopLeft),
                context: try makeContext())
            let recordedRequestsNow = await rig.transport.recordedRequests()
            let sent = try XCTUnwrap(recordedRequestsNow.first)
            XCTAssertEqual(sent.urlString, "http://localhost:11434/api/chat")
            XCTAssertEqual(rig.vault.recordedResolveCount(), 0)
            XCTAssertNil(headerValue("Authorization", in: sent))
            XCTAssertEqual(stringValue(try bodyJSON(sent)["model"]), "llava")
        }
    }

    func testTranslationFullRequestShapes() async throws {
        // DeepL：DeepL-Auth-Key 头 + text 数组形态。
        do {
            let definition = try definitionByRaw("mactool.provider.translation.deepl")
            let rig = try makeRig(
                definition: definition,
                behavior: .respond(ProviderDirectoryHTTPResponse(
                    statusCode: 200, headers: [:], body: T55Fixture.translationCannedBody)))
            let provider = try ProviderDirectoryTranslationProvider(
                definition: definition, configuration: rig.configuration, executor: rig.executor)
            _ = try await provider.invoke(
                try TranslationRequest(
                    sourceText: "Hello", sourceLanguage: "en", targetLanguage: "zh"),
                context: try makeContext())
            let recordedRequestsNow = await rig.transport.recordedRequests()
            let sent = try XCTUnwrap(recordedRequestsNow.first)
            XCTAssertEqual(sent.path, "/v2/translate")
            XCTAssertEqual(headerValue("DeepL-Auth-Key", in: sent), T55Fixture.secret)
            let body = try bodyJSON(sent)
            XCTAssertEqual(arrayValue(body["text"]).compactMap { stringValue($0) }, ["Hello"])
            XCTAssertEqual(stringValue(body["target_lang"]), "zh")
            XCTAssertEqual(stringValue(body["source_lang"]), "en")
        }
        // Claude：x-api-key 头 + messages 形态。
        do {
            let definition = try definitionByRaw("mactool.provider.translation.claude")
            let rig = try makeRig(
                definition: definition,
                behavior: .respond(ProviderDirectoryHTTPResponse(
                    statusCode: 200, headers: [:], body: T55Fixture.translationCannedBody)))
            let provider = try ProviderDirectoryTranslationProvider(
                definition: definition, configuration: rig.configuration, executor: rig.executor)
            _ = try await provider.invoke(
                try TranslationRequest(sourceText: "Hello", targetLanguage: "zh"),
                context: try makeContext())
            let recordedRequestsNow = await rig.transport.recordedRequests()
            let sent = try XCTUnwrap(recordedRequestsNow.first)
            XCTAssertEqual(sent.path, "/v1/messages")
            XCTAssertEqual(headerValue("x-api-key", in: sent), T55Fixture.secret)
            let body = try bodyJSON(sent)
            XCTAssertEqual(stringValue(body["model"]), "claude-sonnet-4-5")
            let messages = arrayValue(body["messages"])
            XCTAssertTrue(
                (stringValue(messages.first?["content"]) ?? "").contains("Hello"))
        }
        // OpenAI（附加）：Bearer 头 + 对话形态。
        do {
            let definition = try definitionByRaw("mactool.provider.translation.openai")
            let rig = try makeRig(
                definition: definition,
                behavior: .respond(ProviderDirectoryHTTPResponse(
                    statusCode: 200, headers: [:], body: T55Fixture.translationCannedBody)))
            let provider = try ProviderDirectoryTranslationProvider(
                definition: definition, configuration: rig.configuration, executor: rig.executor)
            _ = try await provider.invoke(
                try TranslationRequest(sourceText: "Hello", targetLanguage: "zh"),
                context: try makeContext())
            let recordedRequestsNow = await rig.transport.recordedRequests()
            let sent = try XCTUnwrap(recordedRequestsNow.first)
            XCTAssertEqual(sent.path, "/v1/chat/completions")
            XCTAssertEqual(
                headerValue("Authorization", in: sent), "Bearer \(T55Fixture.secret)")
            XCTAssertEqual(stringValue(try bodyJSON(sent)["model"]), "gpt-4o-mini")
        }
    }

    func testUploadFullRequestShapes() async throws {
        let request = try UploadRequest(
            resourceID: ResourceID("res-t55-upload"),
            objectKey: T55Fixture.uploadObjectKey,
            mimeType: "image/png",
            sha256: UploadCanonicalVectors.canonicalSHA256,
            byteLength: 4,
            accountRef: T55Fixture.accountRef)
        // 阿里云 OSS：PUT 路径 + SigV4 头 + 内容摘要头。
        do {
            let definition = try definitionByRaw("mactool.provider.upload.aliyun-oss")
            let rig = try makeRig(
                definition: definition,
                behavior: .respond(ProviderDirectoryHTTPResponse(
                    statusCode: 200, headers: [:], body: T55Fixture.uploadCannedBody)))
            let provider = try ProviderDirectoryUploadProvider(
                definition: definition, configuration: rig.configuration, executor: rig.executor)
            _ = try await provider.execute(
                request: request, payload: T55Fixture.uploadPayload, historyDedupeKey: "upload-t55-full")
            let recordedRequestsNow = await rig.transport.recordedRequests()
            let sent = try XCTUnwrap(recordedRequestsNow.first)
            XCTAssertEqual(sent.method, "PUT")
            XCTAssertEqual(
                sent.urlString,
                "https://aliyun-oss.example.invalid/bucket-mactool-test/screenshots/2026-12-10/hello.png")
            let authorization = try XCTUnwrap(headerValue("Authorization", in: sent))
            XCTAssertTrue(
                authorization.hasPrefix(
                    "AWS4-HMAC-SHA256 Credential=\(T55Fixture.accessKeyID)/provider-directory, Signature="))
            XCTAssertEqual(authorization.split(separator: "=").last?.count, 64)
            XCTAssertEqual(headerValue("Content-Type", in: sent), "image/png")
            XCTAssertEqual(
                headerValue("X-Content-Sha256", in: sent),
                UploadCanonicalVectors.canonicalSHA256)
        }
        // Cloudflare R2（附加）：空正文按 T53 口径以响应头合成成功。
        do {
            let definition = try definitionByRaw("mactool.provider.upload.cloudflare-r2")
            let rig = try makeRig(
                definition: definition,
                behavior: .respond(ProviderDirectoryHTTPResponse(
                    statusCode: 200, headers: ["ETag": "t55-r2-etag"], body: Data())))
            let provider = try ProviderDirectoryUploadProvider(
                definition: definition, configuration: rig.configuration, executor: rig.executor)
            let outcome = try await provider.execute(
                request: request, payload: T55Fixture.uploadPayload, historyDedupeKey: "upload-t55-r2")
            guard case .succeeded(let success) = outcome else {
                return XCTFail("空正文 2xx 应合成 succeeded")
            }
            XCTAssertEqual(success.objectID, "t55-r2-etag")
            XCTAssertEqual(
                success.accessURL,
                "https://cloudflare-r2.example.invalid/bucket-mactool-test/screenshots/2026-12-10/hello.png")
            XCTAssertEqual(success.sha256, UploadCanonicalVectors.canonicalSHA256)
        }
    }

    // MARK: 错误矩阵（逐族：5xx / 畸形 / 取消）

    func testOCRErrorMatrix() async throws {
        let definition = try definitionByRaw("mactool.provider.ocr.baidu")
        let request = try OCRRecognizeRequest(
            resourceID: ResourceID("res-t55-ocr-err"),
            pixelWidth: 4000, pixelHeight: 3000,
            orientation: .up, coordinateSpace: .normalizedTopLeft)
        func provider(behavior: T55FakeBehavior) throws -> (ProviderDirectoryOCRProvider, Rig) {
            let rig = try makeRig(definition: definition, behavior: behavior)
            return (
                try ProviderDirectoryOCRProvider(
                    definition: definition, configuration: rig.configuration,
                    executor: rig.executor),
                rig)
        }

        // 5xx → businessFailure/safe（T51 纯计算口径），恰一次不重试。
        do {
            let (provider, rig) = try provider(behavior: .respond(
                ProviderDirectoryHTTPResponse(statusCode: 503, headers: [:], body: Data("{}".utf8))))
            let error = await capturePluginError {
                _ = try await provider.invoke(request, context: try self.makeContext())
            }
            let pluginError = try XCTUnwrap(error as? PluginError)
            XCTAssertEqual(pluginError.kind, .businessFailure)
            XCTAssertEqual(pluginError.retry, .safe)
            XCTAssertEqual(
                pluginError.details,
                .object([
                    "error": .string("http_server_error"),
                    "statusCode": .number(.int(503))
                ]))
            assertNoSecretInError(error)
            let t55Awaited18 = await rig.transport.callCount()
            XCTAssertEqual(t55Awaited18, 1)
        }
        // 畸形响应 → businessFailure/never + malformedResponse。
        do {
            let (provider, rig) = try provider(behavior: .respond(
                ProviderDirectoryHTTPResponse(statusCode: 200, headers: [:], body: Data("not-json".utf8))))
            let error = await capturePluginError {
                _ = try await provider.invoke(request, context: try self.makeContext())
            }
            let pluginError = try XCTUnwrap(error as? PluginError)
            XCTAssertEqual(pluginError.kind, .businessFailure)
            XCTAssertEqual(pluginError.retry, .never)
            XCTAssertEqual(
                pluginError.details,
                .object([
                    "error": .string("malformedResponse"),
                    "field": .string("response")
                ]))
            assertNoSecretInError(error)
            let t55Awaited17 = await rig.transport.callCount()
            XCTAssertEqual(t55Awaited17, 1)
        }
        // 取消（上下文先行）→ cancelled，传输与凭据零触达。
        do {
            let (provider, rig) = try provider(behavior: .respond(
                ProviderDirectoryHTTPResponse(statusCode: 200, headers: [:], body: T55Fixture.ocrCannedBody)))
            let cancelledContext = try OperationContextFixture.makeContext(isCancelled: true)
            let error = await capturePluginError {
                _ = try await provider.invoke(request, context: cancelledContext)
            }
            XCTAssertEqual((error as? PluginError)?.kind, .cancelled)
            let t55Awaited16 = await rig.transport.callCount()
            XCTAssertEqual(t55Awaited16, 0)
            XCTAssertEqual(rig.vault.recordedResolveCount(), 0)
        }
        // 取消（传输中）→ cancelled，单次调用即停。
        do {
            let (provider, rig) = try provider(behavior: .failCancelled)
            let error = await capturePluginError {
                _ = try await provider.invoke(request, context: try self.makeContext())
            }
            XCTAssertEqual((error as? PluginError)?.kind, .cancelled)
            assertNoSecretInError(error)
            let t55Awaited15 = await rig.transport.callCount()
            XCTAssertEqual(t55Awaited15, 1)
        }
    }

    func testTranslationErrorMatrix() async throws {
        let definition = try definitionByRaw("mactool.provider.translation.deepl")
        let request = try TranslationRequest(sourceText: "Hello", targetLanguage: "zh")
        func provider(behavior: T55FakeBehavior) throws -> (ProviderDirectoryTranslationProvider, Rig) {
            let rig = try makeRig(definition: definition, behavior: behavior)
            return (
                try ProviderDirectoryTranslationProvider(
                    definition: definition, configuration: rig.configuration,
                    executor: rig.executor),
                rig)
        }

        // 5xx → businessFailure/never（T52 零译文口径）。
        do {
            let (provider, rig) = try provider(behavior: .respond(
                ProviderDirectoryHTTPResponse(statusCode: 503, headers: [:], body: Data("{}".utf8))))
            let error = await capturePluginError {
                _ = try await provider.invoke(request, context: try self.makeContext())
            }
            let pluginError = try XCTUnwrap(error as? PluginError)
            XCTAssertEqual(pluginError.kind, .businessFailure)
            XCTAssertEqual(pluginError.retry, .never)
            XCTAssertEqual(
                pluginError.details,
                .object([
                    "error": .string("http_server_error"),
                    "statusCode": .number(.int(503))
                ]))
            assertNoSecretInError(error)
            let t55Awaited14 = await rig.transport.callCount()
            XCTAssertEqual(t55Awaited14, 1)
        }
        // 畸形响应 → invalidState + malformedResponse（T52 组装拒绝口径）。
        do {
            let (provider, rig) = try provider(behavior: .respond(
                ProviderDirectoryHTTPResponse(statusCode: 200, headers: [:], body: Data("not-json".utf8))))
            let error = await capturePluginError {
                _ = try await provider.invoke(request, context: try self.makeContext())
            }
            let pluginError = try XCTUnwrap(error as? PluginError)
            XCTAssertEqual(pluginError.kind, .invalidState)
            XCTAssertEqual(
                pluginError.details, .object(["error": .string("malformedResponse")]))
            assertNoSecretInError(error)
            let t55Awaited13 = await rig.transport.callCount()
            XCTAssertEqual(t55Awaited13, 1)
        }
        // 多帧跳号 → invalidState + sequenceGap（T52 组装口径细节）。
        do {
            let body = Data(
                #"{"chunks":[{"seq":1,"deltaText":"你好","isFinal":false},{"seq":3,"deltaText":"世界","isFinal":true}]}"#
                    .utf8)
            let (provider, rig) = try provider(behavior: .respond(
                ProviderDirectoryHTTPResponse(statusCode: 200, headers: [:], body: body)))
            let error = await capturePluginError {
                _ = try await provider.invoke(request, context: try self.makeContext())
            }
            let pluginError = try XCTUnwrap(error as? PluginError)
            XCTAssertEqual(pluginError.kind, .invalidState)
            XCTAssertEqual(
                pluginError.details,
                .object([
                    "error": .string("sequenceGap"),
                    "expected": .number(.int(2)),
                    "actual": .number(.int(3))
                ]))
            let t55Awaited12 = await rig.transport.callCount()
            XCTAssertEqual(t55Awaited12, 1)
        }
        // 截断 → incomplete/truncated（不伪装完成）。
        do {
            let body = Data(
                #"{"translatedText":"你好，","detectedSourceLanguage":"en","finishReason":"length"}"#.utf8)
            let (provider, rig) = try provider(behavior: .respond(
                ProviderDirectoryHTTPResponse(statusCode: 200, headers: [:], body: body)))
            let response = try await provider.invoke(request, context: try makeContext())
            XCTAssertEqual(response.completionStatus, .incomplete)
            XCTAssertEqual(response.incompleteReason, .truncated)
            XCTAssertEqual(response.translatedText, "你好，")
            XCTAssertEqual(response.lastSeq, 1)
            try assertSchemaAccepts(response, schema: TranslationServiceContract.responseSchema)
            let t55Awaited11 = await rig.transport.callCount()
            XCTAssertEqual(t55Awaited11, 1)
        }
        // 传输断开 → T52 冻结表 disconnected = businessFailure。
        do {
            let (provider, rig) = try provider(behavior: .fail(.connectionLost))
            let error = await capturePluginError {
                _ = try await provider.invoke(request, context: try self.makeContext())
            }
            XCTAssertEqual((error as? PluginError)?.kind, .businessFailure)
            XCTAssertEqual(
                (error as? PluginError)?.kind,
                AppleTranslationProvider.pluginError(for: .disconnected).kind)
            assertNoSecretInError(error)
            let t55Awaited10 = await rig.transport.callCount()
            XCTAssertEqual(t55Awaited10, 1)
        }
        // 取消（传输中）→ cancelled，单次调用即停。
        do {
            let (provider, rig) = try provider(behavior: .failCancelled)
            let error = await capturePluginError {
                _ = try await provider.invoke(request, context: try self.makeContext())
            }
            XCTAssertEqual((error as? PluginError)?.kind, .cancelled)
            assertNoSecretInError(error)
            let t55Awaited9 = await rig.transport.callCount()
            XCTAssertEqual(t55Awaited9, 1)
        }
    }

    func testUploadErrorMatrix() async throws {
        let definition = try definitionByRaw("mactool.provider.upload.aliyun-oss")
        let request = try UploadRequest(
            resourceID: ResourceID("res-t55-upload-err"),
            objectKey: T55Fixture.uploadObjectKey,
            mimeType: "image/png",
            sha256: UploadCanonicalVectors.canonicalSHA256,
            byteLength: 4,
            accountRef: T55Fixture.accountRef)
        func provider(behavior: T55FakeBehavior) throws -> (ProviderDirectoryUploadProvider, Rig) {
            let rig = try makeRig(definition: definition, behavior: behavior)
            return (
                try ProviderDirectoryUploadProvider(
                    definition: definition, configuration: rig.configuration,
                    executor: rig.executor),
                rig)
        }
        func execute(
            _ provider: ProviderDirectoryUploadProvider
        ) async throws -> UploadObjectOutcome {
            try await provider.execute(
                request: request, payload: T55Fixture.uploadPayload,
                historyDedupeKey: "upload-t55-err")
        }

        // 5xx → dependencyUnavailable（T53 口径），不重试。
        do {
            let (provider, rig) = try provider(behavior: .respond(
                ProviderDirectoryHTTPResponse(statusCode: 503, headers: [:], body: Data())))
            let error = await capturePluginError { _ = try await execute(provider) }
            let pluginError = try XCTUnwrap(error as? PluginError)
            XCTAssertEqual(pluginError.kind, .dependencyUnavailable)
            assertNoSecretInError(error)
            let t55Awaited8 = await rig.transport.callCount()
            XCTAssertEqual(t55Awaited8, 1)
        }
        // 4xx → businessFailure/never 且不合成未知终态（T53 口径）。
        do {
            let (provider, rig) = try provider(behavior: .respond(
                ProviderDirectoryHTTPResponse(statusCode: 403, headers: [:], body: Data())))
            let error = await capturePluginError { _ = try await execute(provider) }
            let pluginError = try XCTUnwrap(error as? PluginError)
            XCTAssertEqual(pluginError.kind, .businessFailure)
            XCTAssertEqual(pluginError.retry, .never)
            XCTAssertEqual(pluginError.outcome, .none)
            assertNoSecretInError(error)
            let t55Awaited7 = await rig.transport.callCount()
            XCTAssertEqual(t55Awaited7, 1)
        }
        // 畸形成功正文 → businessFailure/never + malformedResponse。
        do {
            let (provider, rig) = try provider(behavior: .respond(
                ProviderDirectoryHTTPResponse(statusCode: 200, headers: [:], body: Data("not-json".utf8))))
            let error = await capturePluginError { _ = try await execute(provider) }
            let pluginError = try XCTUnwrap(error as? PluginError)
            XCTAssertEqual(pluginError.kind, .businessFailure)
            XCTAssertEqual(
                pluginError.details, .object(["error": .string("malformedResponse")]))
            assertNoSecretInError(error)
            let t55Awaited6 = await rig.transport.callCount()
            XCTAssertEqual(t55Awaited6, 1)
        }
        // 含糊失败 → 未知终态（三不变量由 DTO 强制），绝不重放。
        do {
            let (provider, rig) = try provider(behavior: .fail(.connectionLost))
            let outcome = try await execute(provider)
            guard case .unknown(let unknown) = outcome else {
                return XCTFail("含糊失败应为 unknown 终态")
            }
            XCTAssertEqual(unknown.unknownReason, .connectionLost)
            XCTAssertEqual(unknown.sideEffectOutcome, .unknown)
            XCTAssertEqual(unknown.retryAdvice, .never)
            XCTAssertFalse(unknown.allowsAutomaticReplay)
            try assertSchemaAccepts(unknown, schema: UploadServiceContract.unknownSchema)
            XCTAssertFalse(String(describing: unknown).contains(T55Fixture.secret))
            let t55Awaited5 = await rig.transport.callCount()
            XCTAssertEqual(t55Awaited5, 1)
        }
        // 取消（派发后）→ 未知终态 cancelledAfterDispatch，单次即停。
        do {
            let (provider, rig) = try provider(behavior: .failCancelled)
            let outcome = try await execute(provider)
            guard case .unknown(let unknown) = outcome else {
                return XCTFail("派发后取消应为 unknown 终态")
            }
            XCTAssertEqual(unknown.unknownReason, .cancelledAfterDispatch)
            XCTAssertFalse(unknown.allowsAutomaticReplay)
            let t55Awaited4 = await rig.transport.callCount()
            XCTAssertEqual(t55Awaited4, 1)
        }
        // 派发前确定失败 → dependencyUnavailable（确定未受理）。
        do {
            let (provider, rig) = try provider(behavior: .fail(.definiteFailure))
            let error = await capturePluginError { _ = try await execute(provider) }
            XCTAssertEqual((error as? PluginError)?.kind, .dependencyUnavailable)
            assertNoSecretInError(error)
            let t55Awaited3 = await rig.transport.callCount()
            XCTAssertEqual(t55Awaited3, 1)
        }
    }

    // MARK: 端点覆盖与目的地策略

    func testEndpointOverrideAndDestinationPolicy() async throws {
        // 配置覆盖端点（过名单校验后生效）：自定义翻译端点。
        do {
            let definition = try definitionByRaw("mactool.provider.translation.custom")
            let rig = try makeRig(
                definition: definition,
                behavior: .respond(ProviderDirectoryHTTPResponse(
                    statusCode: 200, headers: [:], body: T55Fixture.translationCannedBody)),
                allowedHosts: ["custom-tenant.example.invalid"],
                endpointOverride: "https://custom-tenant.example.invalid/v9")
            let provider = try ProviderDirectoryTranslationProvider(
                definition: definition, configuration: rig.configuration, executor: rig.executor)
            _ = try await provider.invoke(
                try TranslationRequest(sourceText: "Hello", targetLanguage: "zh"),
                context: try makeContext())
            let recordedRequestsNow = await rig.transport.recordedRequests()
            let sent = try XCTUnwrap(recordedRequestsNow.first)
            XCTAssertTrue(
                sent.urlString.hasPrefix("https://custom-tenant.example.invalid/v9/translate"),
                "覆盖端点应替换假端点基址：\(sent.urlString)")
        }
        // 主机不在名单 → permissionDenied，凭据零取用、传输零调用。
        do {
            let definition = try definitionByRaw("mactool.provider.ocr.baidu")
            let rig = try makeRig(
                definition: definition,
                behavior: .respond(ProviderDirectoryHTTPResponse(
                    statusCode: 200, headers: [:], body: T55Fixture.ocrCannedBody)),
                allowedHosts: ["unrelated.example.invalid"])
            let provider = try ProviderDirectoryOCRProvider(
                definition: definition, configuration: rig.configuration, executor: rig.executor)
            let error = await capturePluginError {
                _ = try await provider.invoke(
                    try OCRRecognizeRequest(
                        resourceID: ResourceID("res-t55-policy"),
                        pixelWidth: 100, pixelHeight: 100,
                        orientation: .up, coordinateSpace: .normalizedTopLeft),
                    context: try self.makeContext())
            }
            XCTAssertEqual((error as? PluginError)?.kind, .permissionDenied)
            assertNoSecretInError(error)
            XCTAssertEqual(rig.vault.recordedResolveCount(), 0)
            let t55Awaited2 = await rig.transport.callCount()
            XCTAssertEqual(t55Awaited2, 0)
        }
        // http 非环回覆盖端点 → permissionDenied，零发送。
        do {
            let definition = try definitionByRaw("mactool.provider.translation.custom")
            let rig = try makeRig(
                definition: definition,
                behavior: .respond(ProviderDirectoryHTTPResponse(
                    statusCode: 200, headers: [:], body: T55Fixture.translationCannedBody)),
                allowedHosts: ["custom-tenant.example.invalid"],
                endpointOverride: "http://custom-tenant.example.invalid/v9")
            let provider = try ProviderDirectoryTranslationProvider(
                definition: definition, configuration: rig.configuration, executor: rig.executor)
            let error = await capturePluginError {
                _ = try await provider.invoke(
                    try TranslationRequest(sourceText: "Hello", targetLanguage: "zh"),
                    context: try self.makeContext())
            }
            XCTAssertEqual((error as? PluginError)?.kind, .permissionDenied)
            let t55Awaited1 = await rig.transport.callCount()
            XCTAssertEqual(t55Awaited1, 0)
        }
    }

    // MARK: 资源计数归零

    func testResourceCounterReturnsToZero() async throws {
        let counter = ResourceCounter()
        let definition = try definitionByRaw("mactool.provider.ocr.baidu")
        let rig = try makeRig(
            definition: definition,
            behavior: .respond(ProviderDirectoryHTTPResponse(
                statusCode: 200, headers: [:], body: T55Fixture.ocrCannedBody)))
        let provider = try ProviderDirectoryOCRProvider(
            definition: definition, configuration: rig.configuration, executor: rig.executor)

        counter.acquire(.task, identifier: "t55-directory-invoke")
        let response = try await provider.invoke(
            try OCRRecognizeRequest(
                resourceID: ResourceID("res-t55-counter"),
                pixelWidth: 4000, pixelHeight: 3000,
                orientation: .up, coordinateSpace: .normalizedTopLeft),
            context: try makeContext())
        counter.release(.task, identifier: "t55-directory-invoke")

        XCTAssertEqual(response.plainText, "你好\n世界")
        assertNoLeaks(counter)
        XCTAssertEqual(counter.totalActiveCount, 0)
    }
}
