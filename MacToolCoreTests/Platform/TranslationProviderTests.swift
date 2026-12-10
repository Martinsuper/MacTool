//
// TranslationProviderTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T52 首个翻译 Provider 单元测试（docs/plugin-implementation-tasks.md T52；
// Translation 契约冻结于 T29-02）：
// - 完整非流式、流式多帧组装全文一致、跳号/重复/终帧后追加拒绝；
// - 断流部分译文 incomplete + 五类原因映射（冻结表逐项锁定）、
//   零译文结构化 PluginError 失败通道（五类逐项锁定）；
// - 源语言空透传、目标语言非法经 DTO 拒绝、响应 schema 校验、
//   自定义术语/领域提示原样透传计数断言；
// - Provider 身份与冻结目录条目一致；结尾资源计数归零。
//
// 自动测试默认离线：全部经内存假后端，严禁真实翻译服务调用、
// 严禁真实 Task.sleep。
//

import CoreTypes
import Foundation
import PlatformServices
import PluginSDK
import ServiceContracts
import XCTest

// MARK: - 假后端

/// 可控假翻译后端：非流式/流式脚本可配，记录调用计数与收到的选项。
private actor T52FakeTranslationBackend: TranslationBackend {
    typealias NonStreamingHandler = @Sendable (
        String, TranslationBackendOptions
    ) async throws -> TranslationBackendOutcome
    typealias StreamingHandler = @Sendable (
        String,
        TranslationBackendOptions,
        @escaping @Sendable (TranslationBackendFrame) async throws -> Void
    ) async throws -> String?

    private let nonStreamingHandler: NonStreamingHandler
    private let streamingHandler: StreamingHandler

    /// 非流式调用计数。
    private(set) var nonStreamingCallCount = 0
    /// 流式调用计数。
    private(set) var streamingCallCount = 0
    /// 历次调用收到的后端选项（按调用序）。
    private(set) var receivedOptions: [TranslationBackendOptions] = []

    init(nonStreaming: @escaping NonStreamingHandler,
         streaming: @escaping StreamingHandler) {
        self.nonStreamingHandler = nonStreaming
        self.streamingHandler = streaming
    }

    func translateNonStreaming(
        text: String, options: TranslationBackendOptions
    ) async throws -> TranslationBackendOutcome {
        nonStreamingCallCount += 1
        receivedOptions.append(options)
        return try await nonStreamingHandler(text, options)
    }

    func translateStreaming(
        text: String,
        options: TranslationBackendOptions,
        emit: @escaping @Sendable (TranslationBackendFrame) async throws -> Void
    ) async throws -> String? {
        streamingCallCount += 1
        receivedOptions.append(options)
        return try await streamingHandler(text, options, emit)
    }

    /// 脚本工厂：非流式固定 outcome；流式不使用（抛未预期调用）。
    static func nonStreaming(outcome: TranslationBackendOutcome) -> T52FakeTranslationBackend {
        T52FakeTranslationBackend(
            nonStreaming: { _, _ in outcome },
            streaming: { _, _, _ in
                throw TranslationBackendError.providerError
            }
        )
    }

    /// 脚本工厂：非流式固定抛错。
    static func nonStreaming(error: TranslationBackendError) -> T52FakeTranslationBackend {
        T52FakeTranslationBackend(
            nonStreaming: { _, _ in throw error },
            streaming: { _, _, _ in
                throw TranslationBackendError.providerError
            }
        )
    }

    /// 脚本工厂：流式逐帧 emit（传播 emit 抛错），随后按脚本收尾。
    static func streaming(
        frames: [TranslationBackendFrame],
        detectedSourceLanguage: String? = nil,
        thenThrow error: (any Error)? = nil
    ) -> T52FakeTranslationBackend {
        T52FakeTranslationBackend(
            nonStreaming: { _, _ in
                throw TranslationBackendError.providerError
            },
            streaming: { _, _, emit in
                for frame in frames {
                    try await emit(frame)
                }
                if let error { throw error }
                return detectedSourceLanguage
            }
        )
    }
}

// MARK: - 测试

final class TranslationProviderTests: XCTestCase {
    // MARK: 夹具

    private func makeContext(isCancelled: Bool = false) throws -> StaticOperationContext {
        try OperationContextFixture.makeContext(
            isCancelled: isCancelled, operationIDRaw: "op-translation-t52")
    }

    private func makeRequest(
        sourceText: String = "Hello, world.",
        sourceLanguage: String? = nil,
        targetLanguage: String = "zh",
        domainHint: String? = nil,
        terminologyHints: [String] = [],
        isStreaming: Bool = false
    ) throws -> TranslationRequest {
        try TranslationRequest(
            sourceText: sourceText,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            domainHint: domainHint,
            terminologyHints: terminologyHints,
            isStreaming: isStreaming
        )
    }

    private func assertPluginErrorKind(
        _ error: Error, _ kind: PlatformErrorKind,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let pluginError = error as? PluginError
        XCTAssertEqual(pluginError?.kind, kind, "应为 PluginError(kind: \(kind))：\(error)",
                       file: file, line: line)
    }

    private func assertResponseSchemaAccepts(
        _ response: TranslationResponse,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let data = try JSONEncoder().encode(response)
        let value = try JSONDecoder().decode(JSONValue.self, from: data)
        XCTAssertTrue(
            TranslationServiceContract.responseSchema.accepts(value),
            "响应应通过冻结 response schema：\(value)", file: file, line: line)
        XCTAssertTrue(
            TranslationServiceContract.responseSchema.validate(value).isEmpty,
            "响应 schema 校验应无失败项", file: file, line: line)
    }

    // MARK: 身份与目录

    func testProviderIdentityMatchesFrozenCatalog() throws {
        XCTAssertEqual(
            AppleTranslationProvider.providerID.rawValue,
            "mactool.provider.translation.apple")
        let frozen = FrozenServiceProviderList.frozen
        let entry = try XCTUnwrap(
            frozen.entry(providerID: AppleTranslationProvider.providerID))
        XCTAssertEqual(entry.deliveryTaskID, "T52")
        XCTAssertEqual(entry.contractID, TranslationServiceContract.contractID)
        XCTAssertEqual(
            entry.declaredCapabilities, AppleTranslationProvider.declaredCapabilities)
        XCTAssertTrue(entry.declaredCapabilities.contains(
            try CapabilityID("translation.translate")))
        // 服务定义与冻结契约常量一致。
        let definition = AppleTranslationProvider.serviceDefinition
        XCTAssertEqual(definition.contractID, TranslationServiceContract.contractID)
        XCTAssertEqual(definition.contractVersion, TranslationServiceContract.contractVersion)
        XCTAssertEqual(definition.methodID, TranslationServiceContract.methodID)
        XCTAssertEqual(definition.effect, TranslationServiceContract.effect)
        XCTAssertEqual(definition.inputSchema, TranslationServiceContract.requestSchema)
        XCTAssertEqual(definition.outputSchema, TranslationServiceContract.responseSchema)
    }

    // MARK: 非流式

    func testNonStreamingCompletedWithoutFakeSequence() async throws {
        let backend = T52FakeTranslationBackend.nonStreaming(
            outcome: TranslationBackendOutcome(
                text: "你好，世界。", detectedSourceLanguage: "en"))
        let provider = AppleTranslationProvider(backend: backend)
        let response = try await provider.invoke(
            try makeRequest(), context: try makeContext())

        XCTAssertEqual(response.translatedText, "你好，世界。")
        XCTAssertEqual(response.completionStatus, .completed)
        XCTAssertNil(response.incompleteReason)
        // 非流式不伪造增量序号。
        XCTAssertEqual(response.lastSeq, 0)
        XCTAssertEqual(response.detectedSourceLanguage, "en")
        try assertResponseSchemaAccepts(response)

        let t52Received1 = await backend.receivedOptions
        let options = try XCTUnwrap(t52Received1.first)
        let t52Awaited4 = await backend.nonStreamingCallCount
        XCTAssertEqual(t52Awaited4, 1)
        XCTAssertNil(options.sourceLanguage)
        XCTAssertEqual(options.targetLanguage, "zh")
    }

    func testSourceLanguageNilPassesThrough() async throws {
        let backend = T52FakeTranslationBackend.nonStreaming(
            outcome: TranslationBackendOutcome(text: "你好"))
        let provider = AppleTranslationProvider(backend: backend)
        _ = try await provider.invoke(
            try makeRequest(sourceLanguage: nil), context: try makeContext())
        let t52Received2 = await backend.receivedOptions
        let options = try XCTUnwrap(t52Received2.first)
        XCTAssertNil(options.sourceLanguage)

        // 指定源语言同样原样透传。
        _ = try await provider.invoke(
            try makeRequest(sourceLanguage: "en"), context: try makeContext())
        let t52Received3 = await backend.receivedOptions
        let second = try XCTUnwrap(t52Received3.last)
        XCTAssertEqual(second.sourceLanguage, "en")
        let t52Awaited3 = await backend.nonStreamingCallCount
        XCTAssertEqual(t52Awaited3, 2)
    }

    func testTerminologyAndDomainHintsPassThroughUnchanged() async throws {
        let backend = T52FakeTranslationBackend.streaming(
            frames: [TranslationBackendFrame(seq: 1, deltaText: "你好", isFinal: true)])
        let provider = AppleTranslationProvider(backend: backend)
        let request = try makeRequest(
            domainHint: "法律合同",
            terminologyHints: ["MacTool", "插件平台"],
            isStreaming: true)
        _ = try await provider.invoke(request, context: try makeContext())

        let t52Awaited2 = await backend.streamingCallCount
        XCTAssertEqual(t52Awaited2, 1)
        let t52Received4 = await backend.receivedOptions
        let options = try XCTUnwrap(t52Received4.first)
        XCTAssertEqual(options.domainHint, "法律合同")
        XCTAssertEqual(options.terminologyHints, ["MacTool", "插件平台"])
        XCTAssertEqual(options.targetLanguage, "zh")
        XCTAssertNil(options.sourceLanguage)
    }

    func testInvalidTargetLanguageRejectedByDTO() {
        XCTAssertThrowsError(try makeRequest(targetLanguage: "")) { error in
            XCTAssertEqual(
                error as? TranslationContractError,
                .invalidLanguageTag(field: "targetLanguage", value: ""))
        }
        XCTAssertThrowsError(try makeRequest(targetLanguage: "zh ")) { error in
            XCTAssertEqual(
                error as? TranslationContractError,
                .invalidLanguageTag(field: "targetLanguage", value: "zh "))
        }
        XCTAssertThrowsError(try makeRequest(sourceLanguage: "en_US")) { error in
            XCTAssertEqual(
                error as? TranslationContractError,
                .invalidLanguageTag(field: "sourceLanguage", value: "en_US"))
        }
    }

    // MARK: 流式组装

    func testStreamingMultiFrameAssemblesFullText() async throws {
        let backend = T52FakeTranslationBackend.streaming(
            frames: [
                TranslationBackendFrame(seq: 1, deltaText: "你好，", isFinal: false),
                TranslationBackendFrame(seq: 2, deltaText: "世界", isFinal: false),
                TranslationBackendFrame(seq: 3, deltaText: "。", isFinal: true)
            ],
            detectedSourceLanguage: "en")
        let provider = AppleTranslationProvider(backend: backend)
        let response = try await provider.invoke(
            try makeRequest(isStreaming: true), context: try makeContext())

        XCTAssertEqual(response.translatedText, "你好，世界。")
        XCTAssertEqual(response.completionStatus, .completed)
        XCTAssertNil(response.incompleteReason)
        XCTAssertEqual(response.lastSeq, 3)
        XCTAssertEqual(response.detectedSourceLanguage, "en")
        try assertResponseSchemaAccepts(response)
    }

    func testStreamingGapRejected() async throws {
        let backend = T52FakeTranslationBackend.streaming(frames: [
            TranslationBackendFrame(seq: 1, deltaText: "你好", isFinal: false),
            TranslationBackendFrame(seq: 3, deltaText: "世界", isFinal: true)
        ])
        let provider = AppleTranslationProvider(backend: backend)
        do {
            _ = try await provider.invoke(
                try makeRequest(isStreaming: true), context: try makeContext())
            XCTFail("跳号应被拒绝")
        } catch {
            assertPluginErrorKind(error, .invalidState)
            XCTAssertEqual(
                (error as? PluginError)?.details,
                .object([
                    "error": .string("sequenceGap"),
                    "expected": .number(.int(2)),
                    "actual": .number(.int(3))
                ]))
        }
    }

    func testStreamingDuplicateRejected() async throws {
        let backend = T52FakeTranslationBackend.streaming(frames: [
            TranslationBackendFrame(seq: 1, deltaText: "你好", isFinal: false),
            TranslationBackendFrame(seq: 1, deltaText: "世界", isFinal: true)
        ])
        let provider = AppleTranslationProvider(backend: backend)
        do {
            _ = try await provider.invoke(
                try makeRequest(isStreaming: true), context: try makeContext())
            XCTFail("重复序号应被拒绝")
        } catch {
            assertPluginErrorKind(error, .invalidState)
            XCTAssertEqual(
                (error as? PluginError)?.details,
                .object([
                    "error": .string("duplicateOrOutOfOrderSequence"),
                    "seq": .number(.int(1))
                ]))
        }
    }

    func testStreamingAppendAfterFinalRejected() async throws {
        let backend = T52FakeTranslationBackend.streaming(frames: [
            TranslationBackendFrame(seq: 1, deltaText: "你好", isFinal: true),
            TranslationBackendFrame(seq: 2, deltaText: "世界", isFinal: false)
        ])
        let provider = AppleTranslationProvider(backend: backend)
        do {
            _ = try await provider.invoke(
                try makeRequest(isStreaming: true), context: try makeContext())
            XCTFail("终帧后追加应被拒绝")
        } catch {
            assertPluginErrorKind(error, .invalidState)
            XCTAssertEqual(
                (error as? PluginError)?.details,
                .object(["error": .string("chunkAfterFinal")]))
        }
    }

    func testAssemblerRejectsBadFramesDirectly() throws {
        let assembler = TranslationStreamAssembler()
        XCTAssertThrowsError(
            try assembler.append(TranslationBackendFrame(seq: 0, deltaText: "x", isFinal: false))
        ) { error in
            XCTAssertEqual(error as? TranslationContractError, .invalidSequence(0))
        }
        XCTAssertThrowsError(
            try assembler.append(TranslationBackendFrame(seq: 1, deltaText: "", isFinal: false))
        ) { error in
            XCTAssertEqual(error as? TranslationContractError, .emptyDeltaText(seq: 1))
        }
        // 拒绝后状态不变：仍可接受合法首帧。
        XCTAssertTrue(assembler.isEmpty)
        try assembler.append(TranslationBackendFrame(seq: 1, deltaText: "", isFinal: true))
        XCTAssertFalse(assembler.isEmpty)
        XCTAssertEqual(assembler.lastSeq, 1)
        XCTAssertTrue(assembler.sawFinalChunk)
        let assembly = try assembler.assembly()
        XCTAssertEqual(assembly.completionStatus, .completed)
        XCTAssertEqual(assembly.text, "")
    }

    // MARK: 断流与冻结映射

    func testStreamingBackendFailuresMapToIncompleteReasons() async throws {
        let cases: [(TranslationBackendError, TranslationIncompleteReason)] = [
            (.disconnected, .disconnected),
            (.deadlineExceeded, .deadlineExceeded),
            (.cancelled, .cancelled),
            (.truncated, .truncated),
            (.providerError, .providerError)
        ]
        for (backendError, expectedReason) in cases {
            let backend = T52FakeTranslationBackend.streaming(
                frames: [TranslationBackendFrame(seq: 1, deltaText: "你好，", isFinal: false)],
                thenThrow: backendError)
            let provider = AppleTranslationProvider(backend: backend)
            let response = try await provider.invoke(
                try makeRequest(isStreaming: true), context: try makeContext())
            XCTAssertEqual(response.completionStatus, .incomplete, "\(backendError)")
            XCTAssertEqual(response.incompleteReason, expectedReason, "\(backendError)")
            XCTAssertEqual(response.translatedText, "你好，", "\(backendError)")
            XCTAssertEqual(response.lastSeq, 1, "\(backendError)")
            try assertResponseSchemaAccepts(response)
            // 静态映射与集成结果一致。
            XCTAssertEqual(
                AppleTranslationProvider.incompleteReason(for: backendError), expectedReason)
        }
    }

    func testStreamingNormalEndWithoutFinalIsIncomplete() async throws {
        // 流正常收尾却未见终帧：不得伪装 completed，记 providerError 未完成。
        let backend = T52FakeTranslationBackend.streaming(
            frames: [TranslationBackendFrame(seq: 1, deltaText: "你好，", isFinal: false)])
        let provider = AppleTranslationProvider(backend: backend)
        let response = try await provider.invoke(
            try makeRequest(isStreaming: true), context: try makeContext())
        XCTAssertEqual(response.completionStatus, .incomplete)
        XCTAssertEqual(response.incompleteReason, .providerError)
        XCTAssertEqual(response.translatedText, "你好，")
        XCTAssertEqual(response.lastSeq, 1)
    }

    func testZeroTranslationFailureChannelFrozenTable() async throws {
        // 静态冻结表：五类后端错误在零译文时的结构化失败。
        let operationID = try OperationID("op-translation-t52")
        let table: [(TranslationBackendError, PlatformErrorKind)] = [
            (.disconnected, .businessFailure),
            (.deadlineExceeded, .deadlineExceeded),
            (.cancelled, .cancelled),
            (.truncated, .quotaExceeded),
            (.providerError, .businessFailure)
        ]
        for (failure, kind) in table {
            let error = AppleTranslationProvider.pluginError(
                for: failure, operationID: operationID)
            XCTAssertEqual(error.kind, kind, "\(failure)")
            XCTAssertEqual(error.retry, .never, "\(failure)")
            XCTAssertEqual(error.outcome, .none, "\(failure)")
            XCTAssertEqual(error.operationID, operationID, "\(failure)")
        }

        // 非流式集成：零译文失败通道（disconnected / truncated 各一）。
        for (failure, kind) in [table[0], table[3]] {
            let backend = T52FakeTranslationBackend.nonStreaming(error: failure)
            let provider = AppleTranslationProvider(backend: backend)
            do {
                _ = try await provider.invoke(
                    try makeRequest(), context: try makeContext())
                XCTFail("零译文失败应抛 PluginError：\(failure)")
            } catch {
                assertPluginErrorKind(error, kind)
            }
        }

        // 流式集成：零帧即中断同样走失败通道，不构造 incomplete 空响应。
        let streamingBackend = T52FakeTranslationBackend.streaming(
            frames: [], thenThrow: TranslationBackendError.disconnected)
        let streamingProvider = AppleTranslationProvider(backend: streamingBackend)
        do {
            _ = try await streamingProvider.invoke(
                try makeRequest(isStreaming: true), context: try makeContext())
            XCTFail("流式零译文失败应抛 PluginError")
        } catch {
            assertPluginErrorKind(error, .businessFailure)
        }

        // 流式集成：正常收尾却零帧同理走失败通道。
        let emptyBackend = T52FakeTranslationBackend.streaming(frames: [])
        let emptyProvider = AppleTranslationProvider(backend: emptyBackend)
        do {
            _ = try await emptyProvider.invoke(
                try makeRequest(isStreaming: true), context: try makeContext())
            XCTFail("流式零帧正常收尾应抛 PluginError")
        } catch {
            assertPluginErrorKind(error, .businessFailure)
        }
    }

    // MARK: 取消与响应形态

    func testCancelledContextRejectedBeforeBackend() async throws {
        let backend = T52FakeTranslationBackend.nonStreaming(
            outcome: TranslationBackendOutcome(text: "你好"))
        let provider = AppleTranslationProvider(backend: backend)
        do {
            _ = try await provider.invoke(
                try makeRequest(), context: try makeContext(isCancelled: true))
            XCTFail("已取消上下文应在触达后端前拒绝")
        } catch {
            assertPluginErrorKind(error, .cancelled)
        }
        let t52Awaited1 = await backend.nonStreamingCallCount
        XCTAssertEqual(t52Awaited1, 0)
    }

    func testStreamingDetectedLanguageIllegalRejectedByResponseDTO() async throws {
        // 后端报告非法检测标签时 DTO 构造拒绝，Provider 不绕过改写。
        let backend = T52FakeTranslationBackend.nonStreaming(
            outcome: TranslationBackendOutcome(
                text: "你好", detectedSourceLanguage: "en_US"))
        let provider = AppleTranslationProvider(backend: backend)
        do {
            _ = try await provider.invoke(
                try makeRequest(), context: try makeContext())
            XCTFail("非法检测标签应被响应 DTO 拒绝")
        } catch {
            assertPluginErrorKind(error, .invalidState)
            XCTAssertEqual(
                (error as? PluginError)?.details,
                .object([
                    "error": .string("invalidLanguageTag"),
                    "field": .string("detectedSourceLanguage"),
                    "value": .string("en_US")
                ]))
        }
    }

    // MARK: 资源计数

    func testResourceCounterReturnsToZero() async throws {
        let counter = ResourceCounter()
        let backend = T52FakeTranslationBackend.streaming(
            frames: [
                TranslationBackendFrame(seq: 1, deltaText: "你好", isFinal: false),
                TranslationBackendFrame(seq: 2, deltaText: "世界", isFinal: true)
            ],
            detectedSourceLanguage: "en")
        let provider = AppleTranslationProvider(backend: backend)

        counter.acquire(.task, identifier: "translation-invoke")
        let response = try await provider.invoke(
            try makeRequest(isStreaming: true), context: try makeContext())
        counter.release(.task, identifier: "translation-invoke")

        XCTAssertEqual(response.translatedText, "你好世界")
        XCTAssertEqual(response.lastSeq, 2)
        assertNoLeaks(counter)
        XCTAssertEqual(counter.totalActiveCount, 0)
    }
}
