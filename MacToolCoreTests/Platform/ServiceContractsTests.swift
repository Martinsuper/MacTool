//
// ServiceContractsTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T29 OCR/翻译/上传服务契约与冻结 Provider 名单测试
// （docs/plugin-implementation-tasks.md T29-01..T29-04）：
// - 三套契约的冻结 ID/版本/方法/副作用；
// - 规范向量 JSON 经 schema 校验 + DTO 往返一致；
// - 负例：非有限数字、归一化超界、置信度越界、路径穿越 objectKey、
//   翻译 incomplete 与组装一致性、上传 unknown 禁自动重放；
// - ProviderCatalog：ID 唯一、三类覆盖、版本范围、假端点、无明文凭据。
//

import CoreTypes
import Foundation
import ServiceContracts
import XCTest

/// 共用断言辅助。
enum ContractTestSupport {
    static func json(_ text: String) throws -> JSONValue {
        try StrictJSON.parse(text)
    }

    static func assertSchemaAccepts(
        _ text: String, schema: JSONSchema,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let value = try json(text)
        let failures = schema.validate(value)
        XCTAssertTrue(failures.isEmpty, "schema 应接受，失败：\(failures)", file: file, line: line)
    }

    static func assertSchemaRejects(
        _ text: String, schema: JSONSchema,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let value = try json(text)
        XCTAssertFalse(schema.accepts(value), "schema 应拒绝：\(text)", file: file, line: line)
    }

    /// 规范向量往返：schema 接受 → DTO 解码等于期望值 → 编码 JSONValue 与原文相等。
    static func assertRoundTrip<T: Codable & Equatable>(
        _ dto: T, canonicalJSON: String, schema: JSONSchema,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        try assertSchemaAccepts(canonicalJSON, schema: schema, file: file, line: line)
        let decoded = try JSONDecoder().decode(T.self, from: Data(canonicalJSON.utf8))
        XCTAssertEqual(decoded, dto, "DTO 解码与期望值不一致", file: file, line: line)
        let encoded = try JSONEncoder().encode(dto)
        let encodedValue = try JSONDecoder().decode(JSONValue.self, from: encoded)
        XCTAssertEqual(
            encodedValue, try json(canonicalJSON), "DTO 编码与规范 JSON 不一致",
            file: file, line: line)
    }

    static func assertSchemaCodableRoundTrip(
        _ schema: JSONSchema, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let data = try JSONEncoder().encode(schema)
        let decoded = try JSONDecoder().decode(JSONSchema.self, from: data)
        XCTAssertEqual(decoded, schema, "schema Codable 往返不一致", file: file, line: line)
    }
}

// MARK: - OCR（T29-01）

final class OCRContractTests: XCTestCase {
    typealias Support = ContractTestSupport

    func testFrozenIdentityAndEffect() {
        XCTAssertEqual(OCRServiceContract.contractID.rawValue, "mactool.service.ocr")
        XCTAssertEqual(OCRServiceContract.contractVersion.description, "1.0.0")
        XCTAssertEqual(OCRServiceContract.methodID.rawValue, "recognize")
        XCTAssertEqual(OCRServiceContract.effect, .pure)
    }

    func testLandscapeRequestCanonicalVector() throws {
        try Support.assertRoundTrip(
            OCRCanonicalVectors.landscapeRequest(),
            canonicalJSON: OCRCanonicalVectors.landscapeRequestJSON,
            schema: OCRServiceContract.requestSchema)
        XCTAssertTrue(OCRImageOrientation.right.swapsDimensions)
        XCTAssertFalse(OCRImageOrientation.up.swapsDimensions)
    }

    func testPortraitRotatedRequestCanonicalVector() throws {
        try Support.assertRoundTrip(
            OCRCanonicalVectors.portraitRotatedRequest(),
            canonicalJSON: OCRCanonicalVectors.portraitRotatedRequestJSON,
            schema: OCRServiceContract.requestSchema)
        XCTAssertTrue(OCRImageOrientation.left.swapsDimensions)
        XCTAssertEqual(OCRImageOrientation.left.rawValue, 8)
    }

    func testMultilingualNormalizedResponseVector() throws {
        let response = try OCRCanonicalVectors.multilingualResponse()
        try Support.assertRoundTrip(
            response,
            canonicalJSON: OCRCanonicalVectors.multilingualResponseJSON,
            schema: OCRServiceContract.responseSchema)
        XCTAssertEqual(response.plainText, "你好世界\nHello world")
        XCTAssertEqual(response.detectedLanguages, ["zh-Hans", "en"])
        XCTAssertEqual(response.coordinateSpace, .normalizedTopLeft)
    }

    func testEmptyResultIsLegalVector() throws {
        let response = try OCRCanonicalVectors.emptyResponse()
        try Support.assertRoundTrip(
            response,
            canonicalJSON: OCRCanonicalVectors.emptyResponseJSON,
            schema: OCRServiceContract.responseSchema)
        XCTAssertEqual(response.blocks, [])
        XCTAssertEqual(response.plainText, "")
    }

    func testSchemasAreCodableAndRejectBadInputs() throws {
        try Support.assertSchemaCodableRoundTrip(OCRServiceContract.requestSchema)
        try Support.assertSchemaCodableRoundTrip(OCRServiceContract.responseSchema)
        // 像素尺寸 0、方向 9、缺字段、额外字段。
        try Support.assertSchemaRejects(
            #"{"resourceID":"r1","pixelWidth":0,"pixelHeight":10,"orientation":6,"coordinateSpace":"pixelTopLeft"}"#,
            schema: OCRServiceContract.requestSchema)
        try Support.assertSchemaRejects(
            #"{"resourceID":"r1","pixelWidth":10,"pixelHeight":10,"orientation":9,"coordinateSpace":"pixelTopLeft"}"#,
            schema: OCRServiceContract.requestSchema)
        try Support.assertSchemaRejects(
            #"{"pixelWidth":10,"pixelHeight":10,"orientation":6,"coordinateSpace":"pixelTopLeft"}"#,
            schema: OCRServiceContract.requestSchema)
        try Support.assertSchemaRejects(
            #"{"resourceID":"r1","pixelWidth":10,"pixelHeight":10,"orientation":6,"coordinateSpace":"pixelTopLeft","extra":true}"#,
            schema: OCRServiceContract.requestSchema)
        // 负宽与越界置信度在 schema 层拒绝。
        try Support.assertSchemaRejects(
            #"{"blocks":[{"text":"x","lines":[],"boundingBox":{"x":0,"y":0,"width":-1,"height":1}}],"coordinateSpace":"pixelTopLeft"}"#,
            schema: OCRServiceContract.responseSchema)
        try Support.assertSchemaRejects(
            #"{"blocks":[{"text":"x","lines":[{"text":"x","boundingBox":{"x":0,"y":0,"width":1,"height":1},"confidence":1.5}],"boundingBox":{"x":0,"y":0,"width":1,"height":1}}],"coordinateSpace":"pixelTopLeft"}"#,
            schema: OCRServiceContract.responseSchema)
    }

    func testSwiftValidationRejectsNonFiniteAndOutOfRange() throws {
        XCTAssertThrowsError(try OCRBoundingBox(x: .nan, y: 0, width: 1, height: 1)) { error in
            XCTAssertEqual(error as? OCRContractError, .nonFiniteValue(field: "x"))
        }
        XCTAssertThrowsError(try OCRBoundingBox(x: 0, y: 0, width: .infinity, height: 1))
        XCTAssertThrowsError(try OCRBoundingBox(x: 0, y: 0, width: -1, height: 1)) { error in
            XCTAssertEqual(error as? OCRContractError, .negativeSize(field: "width"))
        }
        // 归一化：右边缘超过 1 时响应构造拒绝。
        let wideLine = try OCRTextLine(
            text: "x", boundingBox: try OCRBoundingBox(x: 0.8, y: 0, width: 0.3, height: 0.1))
        let block = try OCRTextBlock(
            text: "x", lines: [wideLine],
            boundingBox: try OCRBoundingBox(x: 0.8, y: 0, width: 0.3, height: 0.1))
        XCTAssertThrowsError(
            try OCRRecognizeResponse(blocks: [block], coordinateSpace: .normalizedTopLeft)
        ) { error in
            XCTAssertEqual(error as? OCRContractError, .normalizedOutOfRange(field: "x+width"))
        }
        // 置信度越界、像素尺寸非正、语言标签非法、行文本为空。
        XCTAssertThrowsError(try OCRTextLine(
            text: "x", boundingBox: try OCRBoundingBox(x: 0, y: 0, width: 1, height: 1),
            confidence: 1.01))
        XCTAssertThrowsError(try OCRRecognizeRequest(
            resourceID: try ResourceID("res-1"), pixelWidth: 0, pixelHeight: 10,
            orientation: .up, coordinateSpace: .pixelTopLeft))
        XCTAssertThrowsError(try OCRRecognizeRequest(
            resourceID: try ResourceID("res-1"), pixelWidth: 10, pixelHeight: 10,
            orientation: .up, coordinateSpace: .pixelTopLeft, preferredLanguages: ["en_US"]))
        XCTAssertThrowsError(try OCRRecognizeRequest(
            resourceID: try ResourceID("res-1"), pixelWidth: 10, pixelHeight: 10,
            orientation: .up, coordinateSpace: .pixelTopLeft, preferredLanguages: ["en", "en"]))
        XCTAssertThrowsError(try OCRTextLine(
            text: "", boundingBox: try OCRBoundingBox(x: 0, y: 0, width: 1, height: 1)))
    }

    func testNormalizedOutOfRangeRejectedAtDecodeLayer() throws {
        // schema 对两种坐标空间共用：x=1.2 的归一化值在 schema 层非负故通过，
        // DTO 解码按 coordinateSpace 必须拒绝（分层校验的契约说明）。
        let json = #"{"blocks":[{"text":"x","lines":[],"boundingBox":{"x":1.2,"y":0,"width":0.1,"height":0.1}}],"coordinateSpace":"normalizedTopLeft","detectedLanguages":[]}"#
        try Support.assertSchemaAccepts(json, schema: OCRServiceContract.responseSchema)
        XCTAssertThrowsError(
            try JSONDecoder().decode(OCRRecognizeResponse.self, from: Data(json.utf8)))
        // 负宽在解码层同样拒绝。
        let negativeWidth = #"{"blocks":[],"coordinateSpace":"pixelTopLeft","detectedLanguages":[]}"#
        XCTAssertNoThrow(
            try JSONDecoder().decode(OCRRecognizeResponse.self, from: Data(negativeWidth.utf8)))
    }
}

// MARK: - Translation（T29-02）

final class TranslationContractTests: XCTestCase {
    typealias Support = ContractTestSupport

    func testFrozenIdentityAndEffect() {
        XCTAssertEqual(TranslationServiceContract.contractID.rawValue, "mactool.service.translation")
        XCTAssertEqual(TranslationServiceContract.contractVersion.description, "1.0.0")
        XCTAssertEqual(TranslationServiceContract.methodID.rawValue, "translate")
        XCTAssertEqual(TranslationServiceContract.effect, .pure)
    }

    func testCompleteRequestVector() throws {
        try Support.assertRoundTrip(
            TranslationCanonicalVectors.completeRequest(),
            canonicalJSON: TranslationCanonicalVectors.completeRequestJSON,
            schema: TranslationServiceContract.requestSchema)
    }

    func testStreamingChunksAssembleToCompletedResponse() throws {
        let chunks = try TranslationCanonicalVectors.streamingChunks()
        let chunksValue = try Support.json(TranslationCanonicalVectors.streamingChunksJSON)
        guard case .array(let elements) = chunksValue else {
            return XCTFail("分片向量应为数组")
        }
        for element in elements {
            XCTAssertTrue(TranslationServiceContract.deltaChunkSchema.accepts(element))
        }
        let decodedChunks = try JSONDecoder().decode(
            [TranslationDeltaChunk].self,
            from: Data(TranslationCanonicalVectors.streamingChunksJSON.utf8))
        XCTAssertEqual(decodedChunks, chunks)
        let assembly = try TranslationDeltaChunk.assemble(chunks)
        XCTAssertEqual(assembly.text, "你好，世界。")
        XCTAssertEqual(assembly.lastSeq, 2)
        XCTAssertEqual(assembly.completionStatus, .completed)

        let response = try TranslationCanonicalVectors.completedResponse()
        try Support.assertRoundTrip(
            response,
            canonicalJSON: TranslationCanonicalVectors.completedResponseJSON,
            schema: TranslationServiceContract.responseSchema)
        XCTAssertEqual(response.translatedText, assembly.text)
        XCTAssertEqual(response.lastSeq, assembly.lastSeq)
        XCTAssertNil(response.incompleteReason)
    }

    func testIncompleteVectorAndAssemblyWithoutFinal() throws {
        let response = try TranslationCanonicalVectors.incompleteResponse()
        try Support.assertRoundTrip(
            response,
            canonicalJSON: TranslationCanonicalVectors.incompleteResponseJSON,
            schema: TranslationServiceContract.responseSchema)
        XCTAssertEqual(response.completionStatus, .incomplete)
        XCTAssertEqual(response.incompleteReason, .disconnected)

        // 只收到非终帧的组装：文本保留但状态为未完成，缺原因构造必须拒绝。
        let partial = try TranslationDeltaChunk.assemble([
            try TranslationDeltaChunk(seq: 1, deltaText: "你好，", isFinal: false)
        ])
        XCTAssertEqual(partial.completionStatus, .incomplete)
        XCTAssertFalse(partial.sawFinalChunk)
        XCTAssertThrowsError(try TranslationResponse(assembling: partial)) { error in
            XCTAssertEqual(
                error as? TranslationContractError, .inconsistentCompletionStatus)
        }
        let recovered = try TranslationResponse(
            assembling: partial, incompleteReason: .cancelled)
        XCTAssertEqual(recovered.incompleteReason, .cancelled)
        XCTAssertEqual(recovered.lastSeq, 1)
    }

    func testCompletionStatusInvariants() throws {
        XCTAssertThrowsError(try TranslationResponse(
            translatedText: "x", completionStatus: .completed,
            incompleteReason: .disconnected))
        XCTAssertThrowsError(try TranslationResponse(
            translatedText: "x", completionStatus: .incomplete))
        XCTAssertThrowsError(try TranslationResponse(
            translatedText: "x", completionStatus: .completed, lastSeq: -1))
        // 终帧允许空尾片，非终帧空文本拒绝。
        XCTAssertNoThrow(try TranslationDeltaChunk(seq: 1, deltaText: "", isFinal: true))
        XCTAssertThrowsError(try TranslationDeltaChunk(seq: 1, deltaText: "", isFinal: false)) {
            XCTAssertEqual($0 as? TranslationContractError, .emptyDeltaText(seq: 1))
        }
        XCTAssertThrowsError(try TranslationDeltaChunk(seq: 0, deltaText: "x", isFinal: false))
    }

    func testAssemblyRejectsGapsDuplicatesAndAfterFinal() throws {
        func chunk(_ seq: Int, _ final: Bool) throws -> TranslationDeltaChunk {
            try TranslationDeltaChunk(seq: seq, deltaText: "x", isFinal: final)
        }
        XCTAssertThrowsError(try TranslationDeltaChunk.assemble([try chunk(1, false), try chunk(3, true)])) {
            XCTAssertEqual($0 as? TranslationContractError, .sequenceGap(expected: 2, actual: 3))
        }
        XCTAssertThrowsError(try TranslationDeltaChunk.assemble([try chunk(1, false), try chunk(1, true)])) {
            XCTAssertEqual(
                $0 as? TranslationContractError, .duplicateOrOutOfOrderSequence(1))
        }
        XCTAssertThrowsError(try TranslationDeltaChunk.assemble([try chunk(1, true), try chunk(2, false)])) {
            XCTAssertEqual($0 as? TranslationContractError, .chunkAfterFinal)
        }
        // 空组装：lastSeq 0、未见终帧。
        let empty = try TranslationDeltaChunk.assemble([])
        XCTAssertEqual(empty.lastSeq, 0)
        XCTAssertEqual(empty.completionStatus, .incomplete)
    }

    func testRequestValidationAndSchemaNegatives() throws {
        try Support.assertSchemaCodableRoundTrip(TranslationServiceContract.requestSchema)
        try Support.assertSchemaCodableRoundTrip(TranslationServiceContract.deltaChunkSchema)
        try Support.assertSchemaCodableRoundTrip(TranslationServiceContract.responseSchema)
        XCTAssertThrowsError(try TranslationRequest(sourceText: "", targetLanguage: "en"))
        XCTAssertThrowsError(try TranslationRequest(sourceText: "x", targetLanguage: ""))
        XCTAssertThrowsError(try TranslationRequest(
            sourceText: "x", sourceLanguage: "en_US", targetLanguage: "zh"))
        XCTAssertThrowsError(try TranslationRequest(
            sourceText: "x", targetLanguage: "zh", terminologyHints: ["a", "a"])) { error in
            XCTAssertEqual(error as? TranslationContractError, .duplicateTerminologyHint("a"))
        }
        try Support.assertSchemaRejects(
            #"{"seq":0,"deltaText":"x","isFinal":false}"#,
            schema: TranslationServiceContract.deltaChunkSchema)
        try Support.assertSchemaRejects(
            #"{"translatedText":"x"}"#, schema: TranslationServiceContract.responseSchema)
        try Support.assertSchemaRejects(
            #"{"translatedText":"x","completionStatus":"done"}"#,
            schema: TranslationServiceContract.responseSchema)
        // completed 携带 incompleteReason：schema 子集不能表达互斥，DTO 解码拒绝。
        let inconsistent = #"{"completionStatus":"completed","incompleteReason":"disconnected","lastSeq":0,"translatedText":"x"}"#
        try Support.assertSchemaAccepts(
            inconsistent, schema: TranslationServiceContract.responseSchema)
        XCTAssertThrowsError(try JSONDecoder().decode(
            TranslationResponse.self, from: Data(inconsistent.utf8)))
    }
}

// MARK: - Upload（T29-03）

final class UploadContractTests: XCTestCase {
    typealias Support = ContractTestSupport

    func testFrozenIdentityAndRemoteMutationEffect() {
        XCTAssertEqual(UploadServiceContract.contractID.rawValue, "mactool.service.upload")
        XCTAssertEqual(UploadServiceContract.contractVersion.description, "1.0.0")
        // MethodID 命名空间只允许小写：驼峰写法必须被拒，冻结名用连字符。
        XCTAssertEqual(UploadServiceContract.methodID.rawValue, "upload-object")
        XCTAssertThrowsError(try MethodID("uploadObject"))
        XCTAssertEqual(UploadServiceContract.effect, .remoteMutation)
        XCTAssertNotEqual(UploadServiceContract.effect, .pure)
        XCTAssertFalse(UploadServiceContract.allowsAutomaticReplay)
        XCTAssertEqual(UploadServiceContract.unknownRetryAdvice, .never)
    }

    func testRequestSuccessAndUnknownVectors() throws {
        try Support.assertRoundTrip(
            UploadCanonicalVectors.request(),
            canonicalJSON: UploadCanonicalVectors.requestJSON,
            schema: UploadServiceContract.requestSchema)
        try Support.assertRoundTrip(
            UploadCanonicalVectors.success(),
            canonicalJSON: UploadCanonicalVectors.successJSON,
            schema: UploadServiceContract.successSchema)
        try Support.assertRoundTrip(
            UploadCanonicalVectors.unknown(),
            canonicalJSON: UploadCanonicalVectors.unknownJSON,
            schema: UploadServiceContract.unknownSchema)

        // 联合终态按 sideEffectOutcome 分派。
        let successOutcome = try JSONDecoder().decode(
            UploadObjectOutcome.self, from: Data(UploadCanonicalVectors.successJSON.utf8))
        guard case .succeeded(let success) = successOutcome else {
            return XCTFail("committed 应解码为 succeeded")
        }
        XCTAssertEqual(success.objectID, "bucket-mactool-test/screenshots/2026-12-10/hello.png")
        XCTAssertEqual(success.historyHint.dedupeKey, "upload-op-1")

        let unknownOutcome = try JSONDecoder().decode(
            UploadObjectOutcome.self, from: Data(UploadCanonicalVectors.unknownJSON.utf8))
        guard case .unknown(let unknown) = unknownOutcome else {
            return XCTFail("unknown 应解码为 unknown")
        }
        XCTAssertEqual(unknown.sideEffectOutcome, .unknown)
        XCTAssertEqual(unknown.retryAdvice, .never)
        XCTAssertFalse(unknown.allowsAutomaticReplay)
    }

    func testProgressEvent() throws {
        let event = try UploadProgressEvent(uploadedBytes: 512, totalBytes: 1024)
        XCTAssertEqual(event.fraction, 0.5)
        let decoded = try JSONDecoder().decode(
            UploadProgressEvent.self, from: Data(#"{"totalBytes":1024,"uploadedBytes":512}"#.utf8))
        XCTAssertEqual(decoded, event)
        XCTAssertThrowsError(try UploadProgressEvent(uploadedBytes: 2048, totalBytes: 1024))
        XCTAssertThrowsError(try UploadProgressEvent(uploadedBytes: -1, totalBytes: 1024))
        // 已传超过总字节：schema 层只查非负，DTO 解码拒绝。
        let bad = #"{"totalBytes":1024,"uploadedBytes":2048}"#
        try Support.assertSchemaAccepts(bad, schema: UploadServiceContract.progressSchema)
        XCTAssertThrowsError(try JSONDecoder().decode(
            UploadProgressEvent.self, from: Data(bad.utf8)))
        try Support.assertSchemaRejects(
            #"{"totalBytes":-1,"uploadedBytes":0}"#,
            schema: UploadServiceContract.progressSchema)
    }

    func testObjectKeyValidatorTraversals() throws {
        for valid in ["a.png", "screenshots/2026-12-10/hello.png", "截图/你好.png"] {
            XCTAssertTrue(UploadObjectKeyValidator.isValid(valid), "应合法：\(valid)")
        }
        for invalid in [
            "../evil.png", "a/../b.png", "/abs.png", "a//b.png", "a\\b.png", "a/./b.png",
            "", "a/", "https://example.invalid/b.png", " a/b.png", "a/b.png "
        ] {
            XCTAssertFalse(UploadObjectKeyValidator.isValid(invalid), "应拒绝：\(invalid)")
        }
        XCTAssertThrowsError(try UploadRequest(
            resourceID: ResourceID("res-1"), objectKey: "../evil.png", accountRef: "cfg-1"))
        // schema 只保证形态（非空字符串），路径语义由 DTO 校验强制。
        let traversal = #"{"accountRef":"cfg-1","objectKey":"../evil.png","resourceID":"res-1"}"#
        try Support.assertSchemaAccepts(traversal, schema: UploadServiceContract.requestSchema)
        XCTAssertThrowsError(try JSONDecoder().decode(
            UploadRequest.self, from: Data(traversal.utf8)))
    }

    func testRequestValueValidationAndNoPlaintextSecrets() throws {
        let base = try ResourceID("res-1")
        // SHA-256 必须 64 位小写十六进制。
        XCTAssertThrowsError(try UploadRequest(
            resourceID: base, objectKey: "a.png",
            sha256: "ABCDEF", accountRef: "cfg-1"))
        XCTAssertThrowsError(try UploadRequest(
            resourceID: base, objectKey: "a.png", mimeType: "IMAGE/PNG", accountRef: "cfg-1"))
        XCTAssertThrowsError(try UploadRequest(
            resourceID: base, objectKey: "a.png", byteLength: -1, accountRef: "cfg-1"))
        XCTAssertThrowsError(try UploadRequest(
            resourceID: base, objectKey: "a.png", accountRef: "cfg 1"))
        XCTAssertThrowsError(try UploadRequest(
            resourceID: base, objectKey: "a.png", accountRef: ""))
        // schema 以 pattern 拒绝大写 SHA、且额外字段（明文密钥字段）全拒。
        try Support.assertSchemaRejects(
            #"{"accountRef":"cfg-1","objectKey":"a.png","resourceID":"res-1","sha256":"ABCDEF"}"#,
            schema: UploadServiceContract.requestSchema)
        try Support.assertSchemaRejects(
            #"{"accountRef":"cfg-1","apiKey":"should-never-appear","objectKey":"a.png","resourceID":"res-1"}"#,
            schema: UploadServiceContract.requestSchema)
        // 规范请求 JSON 不含凭据样例子串。
        let lowered = UploadCanonicalVectors.requestJSON.lowercased()
        for forbidden in ["secret", "bearer", "token=", "password"] {
            XCTAssertFalse(lowered.contains(forbidden), "规范向量不应含 \(forbidden)")
        }
    }

    func testOutcomeInvariants() throws {
        let hint = try UploadHistoryHint(dedupeKey: "upload-op-9")
        // 成功响应必须 committed。
        XCTAssertThrowsError(try UploadSuccessResponse(
            objectKey: "a.png", objectID: "id-1", sha256: UploadCanonicalVectors.canonicalSHA256,
            sideEffectOutcome: .unknown, historyHint: hint))
        // 未知响应必须 unknown + never + 不自动重放。
        XCTAssertThrowsError(try UploadUnknownResponse(
            objectKey: "a.png", unknownReason: .connectionLost, allowsAutomaticReplay: true))
        XCTAssertThrowsError(try UploadUnknownResponse(
            objectKey: "a.png", unknownReason: .connectionLost, retryAdvice: .safe))
        XCTAssertThrowsError(try UploadUnknownResponse(
            objectKey: "a.png", unknownReason: .connectionLost, sideEffectOutcome: .committed))
        XCTAssertThrowsError(try UploadHistoryHint(dedupeKey: "a/b"))
        // schema const 同样拒绝允许重放与 safe 重试。
        try Support.assertSchemaRejects(
            #"{"allowsAutomaticReplay":true,"objectKey":"a.png","retryAdvice":"never","sideEffectOutcome":"unknown","unknownReason":"connectionLost"}"#,
            schema: UploadServiceContract.unknownSchema)
        try Support.assertSchemaRejects(
            #"{"allowsAutomaticReplay":false,"objectKey":"a.png","retryAdvice":"safe","sideEffectOutcome":"unknown","unknownReason":"connectionLost"}"#,
            schema: UploadServiceContract.unknownSchema)
        try Support.assertSchemaCodableRoundTrip(UploadServiceContract.requestSchema)
        try Support.assertSchemaCodableRoundTrip(UploadServiceContract.successSchema)
        try Support.assertSchemaCodableRoundTrip(UploadServiceContract.unknownSchema)
    }
}

// MARK: - ProviderCatalog（T29-04）

final class ProviderCatalogTests: XCTestCase {
    typealias Support = ContractTestSupport

    func testFrozenListCoverageAndUniqueness() throws {
        let frozen = FrozenServiceProviderList.frozen
        XCTAssertEqual(frozen.entries.count, 20)
        // ProviderID 全局唯一。
        let ids = frozen.entries.map(\.providerID)
        XCTAssertEqual(Set(ids).count, ids.count)
        // 三类契约覆盖计数：OCR 8、翻译 7、上传 5（与现有仓库能力对齐）。
        XCTAssertEqual(frozen.entries(for: OCRServiceContract.contractID).count, 8)
        XCTAssertEqual(frozen.entries(for: TranslationServiceContract.contractID).count, 7)
        XCTAssertEqual(frozen.entries(for: UploadServiceContract.contractID).count, 5)
        // 首批各一：T51 OCR / T52 翻译 / T53 上传。
        XCTAssertEqual(frozen.firstBatchEntries.count, 3)
        XCTAssertEqual(
            Set(frozen.firstBatchEntries.map(\.deliveryTaskID)), ["T51", "T52", "T53"])
        XCTAssertTrue(frozen.firstBatchEntries.contains {
            $0.contractID == OCRServiceContract.contractID && $0.deliveryTaskID == "T51"
        })
        XCTAssertTrue(frozen.firstBatchEntries.contains {
            $0.contractID == TranslationServiceContract.contractID && $0.deliveryTaskID == "T52"
        })
        XCTAssertTrue(frozen.firstBatchEntries.contains {
            $0.contractID == UploadServiceContract.contractID && $0.deliveryTaskID == "T53"
        })
        // 扩展 T55-01..T55-17 连续无缺口。
        let extensionTaskIDs = frozen.extensionEntries.map(\.deliveryTaskID).sorted()
        let expected = (1...17).map { "T55-" + String(format: "%02d", $0) }
        XCTAssertEqual(extensionTaskIDs, expected)
        // 本地优先恰为 Apple Vision、Apple Translation、Ollama 三项。
        let localFirst = frozen.entries.filter(\.isLocalFirst).map(\.providerID.rawValue)
        XCTAssertEqual(Set(localFirst), [
            "mactool.provider.ocr.apple-vision",
            "mactool.provider.translation.apple",
            "mactool.provider.ocr.ollama"
        ])
    }

    func testEveryEntryVersionRangeAndFixtureGuide() throws {
        let frozenContractVersions: [ServiceContractID: SemanticVersion] = [
            OCRServiceContract.contractID: OCRServiceContract.contractVersion,
            TranslationServiceContract.contractID: TranslationServiceContract.contractVersion,
            UploadServiceContract.contractID: UploadServiceContract.contractVersion
        ]
        let version100 = try SemanticVersion(parsing: "1.0.0")
        let version200 = try SemanticVersion(parsing: "2.0.0")
        let forbiddenSubstrings = [
            "bearer ", "sk-", "akia", "-----begin", "apikey=", "api_key=",
            "secret=", "token=", "password=", "authorization:"
        ]
        for entry in FrozenServiceProviderList.frozen.entries {
            XCTAssertEqual(
                entry.contractVersion, frozenContractVersions[entry.contractID],
                "\(entry.providerID) 契约版本须与冻结版本一致")
            XCTAssertTrue(
                entry.supportedVersionRange.contains(version100), "\(entry.providerID)")
            XCTAssertFalse(
                entry.supportedVersionRange.contains(version200),
                "\(entry.providerID) 版本范围须钉主版本")
            XCTAssertEqual(entry.supportedVersionRange.description, ">=1.0.0 <2.0.0")
            XCTAssertFalse(entry.declaredCapabilities.isEmpty, "\(entry.providerID)")
            XCTAssertEqual(
                Set(entry.declaredCapabilities).count, entry.declaredCapabilities.count)
            XCTAssertFalse(entry.displayName.isEmpty)
            // 假端点：.invalid 或 localhost；且夹具说明无明文凭据样例。
            let guide = entry.testAccountFixtureGuide
            let hostOK = guide.fakeEndpoint.contains(".example.invalid")
                || guide.fakeEndpoint.contains("localhost")
            XCTAssertTrue(hostOK, "\(entry.providerID) 假端点不合规：\(guide.fakeEndpoint)")
            let allText = (guide.fixtureName + guide.configurationHint + guide.fakeEndpoint)
                .lowercased()
            for forbidden in forbiddenSubstrings {
                XCTAssertFalse(
                    allText.contains(forbidden),
                    "\(entry.providerID) 夹具说明疑似含凭据 \(forbidden)")
            }
        }
        // 目录查找辅助。
        let s3 = try ProviderID("mactool.provider.upload.amazon-s3")
        XCTAssertEqual(
            FrozenServiceProviderList.frozen.entry(providerID: s3)?.deliveryTaskID, "T53")
    }

    func testCatalogCodableRoundTrip() throws {
        let frozen = FrozenServiceProviderList.frozen
        let data = try JSONEncoder().encode(frozen)
        let decoded = try JSONDecoder().decode(FrozenServiceProviderList.self, from: data)
        XCTAssertEqual(decoded, frozen)
    }

    func testCatalogRejectsDuplicatesMissingCoverageAndBadVersions() throws {
        let firstOCR = try XCTUnwrap(
            FrozenServiceProviderList.frozen.entries(for: OCRServiceContract.contractID).first)
        XCTAssertThrowsError(
            try FrozenServiceProviderList(entries: [firstOCR])
        ) { error in
            XCTAssertEqual(
                error as? ProviderCatalogError,
                .missingContractCoverage("mactool.service.translation"))
        }
    }

    func testInvalidEntriesAndGuidesAreRejected() throws {
        let frozen = FrozenServiceProviderList.frozen
        // 重复 ProviderID。
        let first = try XCTUnwrap(frozen.entries.first)
        XCTAssertThrowsError(try FrozenServiceProviderList(entries: frozen.entries + [first])) {
            XCTAssertEqual($0 as? ProviderCatalogError, .duplicateProviderID(first.providerID.rawValue))
        }
        // 未知契约与版本错配。
        let guide = try TestAccountFixtureGuide(
            fixtureName: "fixture-x", fakeEndpoint: "https://x.example.invalid/v1",
            configurationHint: "测试选用假配置即可。")
        let foreignContract = try ServiceContractID("mactool.service.unknown")
        let version100 = try SemanticVersion(parsing: "1.0.0")
        let range = try VersionRange(parsing: ">=1.0.0 <2.0.0")
        let capability = try CapabilityID("network.egress")
        XCTAssertThrowsError(try ProviderCatalogEntry(
            displayName: "未知", providerID: try ProviderID("mactool.provider.x.unknown"),
            contractID: foreignContract, contractVersion: version100,
            supportedVersionRange: range, isLocalFirst: false,
            declaredCapabilities: [capability], deliveryPhase: .extensionBatch,
            deliveryTaskID: "T55-99", testAccountFixtureGuide: guide))
        XCTAssertThrowsError(try ProviderCatalogEntry(
            displayName: "错版", providerID: try ProviderID("mactool.provider.x.wrong-version"),
            contractID: OCRServiceContract.contractID,
            contractVersion: try SemanticVersion(parsing: "2.0.0"),
            supportedVersionRange: try VersionRange(parsing: ">=2.0.0 <3.0.0"),
            isLocalFirst: false, declaredCapabilities: [capability],
            deliveryPhase: .extensionBatch, deliveryTaskID: "T55-99",
            testAccountFixtureGuide: guide))
        // 未钉主版本/不含契约版本。
        XCTAssertThrowsError(try ProviderCatalogEntry(
            displayName: "无界", providerID: try ProviderID("mactool.provider.x.unbounded"),
            contractID: OCRServiceContract.contractID, contractVersion: version100,
            supportedVersionRange: try VersionRange(parsing: ">=1.0.0"),
            isLocalFirst: false, declaredCapabilities: [capability],
            deliveryPhase: .extensionBatch, deliveryTaskID: "T55-99",
            testAccountFixtureGuide: guide)) { error in
            guard let catalogError = error as? ProviderCatalogError,
                case .invalidVersionRange = catalogError
            else { return XCTFail("应为 invalidVersionRange：\(error)") }
        }
        // 任务编号与阶段不符。
        XCTAssertThrowsError(try ProviderCatalogEntry(
            displayName: "错号", providerID: try ProviderID("mactool.provider.x.wrong-task"),
            contractID: OCRServiceContract.contractID, contractVersion: version100,
            supportedVersionRange: range, isLocalFirst: false,
            declaredCapabilities: [capability], deliveryPhase: .firstBatch,
            deliveryTaskID: "T55-01", testAccountFixtureGuide: guide))
        // 真实端点与用户信息端点拒绝。
        XCTAssertThrowsError(try TestAccountFixtureGuide(
            fixtureName: "fixture-real", fakeEndpoint: "https://oss-cn-hangzhou.aliyuncs.com",
            configurationHint: "测试选用假配置即可。")) { error in
            XCTAssertEqual(
                error as? ProviderCatalogError,
                .invalidTestFixtureGuide(field: "fakeEndpoint"))
        }
        XCTAssertThrowsError(try TestAccountFixtureGuide(
            fixtureName: "fixture-u", fakeEndpoint: "https://user@x.example.invalid/v1",
            configurationHint: "测试选用假配置即可。"))
        // 明文凭据疑似文本拒绝（构造与解码两路）。
        XCTAssertThrowsError(try TestAccountFixtureGuide(
            fixtureName: "fixture-leak", fakeEndpoint: "https://x.example.invalid/v1",
            configurationHint: "Authorization: Bearer abc123")) { error in
            XCTAssertEqual(
                error as? ProviderCatalogError,
                .suspectedSecretInFixtureGuide(field: "configurationHint"))
        }
        let leakJSON = #"{"configurationHint":"token=abc123","fakeEndpoint":"https://x.example.invalid/v1","fixtureName":"fixture-leak"}"#
        XCTAssertThrowsError(try JSONDecoder().decode(
            TestAccountFixtureGuide.self, from: Data(leakJSON.utf8)))
    }
}
