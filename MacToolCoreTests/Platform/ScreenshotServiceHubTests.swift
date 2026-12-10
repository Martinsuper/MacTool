//
// ScreenshotServiceHubTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T54 截图服务共享枢纽单元测试（docs/plugin-implementation-tasks.md
// T54；冻结契约 T29、首批 Provider T51/T52/T53 公开面）：
// - 注册/重复/未注册拒绝、默认选择取目录首批条目、显式切换落点
//   与在途快照不串话（TaskBarrier 编排，确定性无竞态）；
// - 三契约转发 DTO 逐字透传相等；成功历史恰一条（含上传去重键、
//   脱敏摘要不含正文标记）；失败/取消/翻译未完成/上传未知不入史；
// - 历史上限淘汰与面板同源一致；配置缺失与账户引用不匹配时
//   处理器零调用；三入口（editor/finder/imageTool）经枢纽同实例
//   的任务/取消/历史/配置行为一致性；
// - 结尾资源计数归零。
//
// 自动测试默认离线：三契约均为假处理器，时间由 VirtualClock
// 手动推进，严禁真实服务调用与真实 Task.sleep（全文无）。
//

import CoreTypes
import Foundation
import PlatformServices
import PluginSDK
import ServiceContracts
import XCTest

// MARK: - 假处理器（三契约各一 + 可切换双提供方由实例区分）

/// 假 OCR 处理器：记录请求，按桩返回/抛错/屏障挂起；可推进注入时钟。
private actor FakeOCRHandler: ScreenshotOCRHandler {
    enum Behavior {
        case respond(OCRRecognizeResponse)
        case fail(PluginError)
        case gated(barrier: TaskBarrier, phase: String, response: OCRRecognizeResponse)
    }

    private var behavior: Behavior
    private let clock: VirtualClock?
    private let advanceMilliseconds: Int64
    private(set) var requests: [OCRRecognizeRequest] = []

    init(behavior: Behavior, clock: VirtualClock? = nil, advanceMilliseconds: Int64 = 0) {
        self.behavior = behavior
        self.clock = clock
        self.advanceMilliseconds = advanceMilliseconds
    }

    func setBehavior(_ newBehavior: Behavior) { behavior = newBehavior }

    func invoke(
        _ input: OCRRecognizeRequest, context: any OperationContext
    ) async throws -> OCRRecognizeResponse {
        requests.append(input)
        if advanceMilliseconds > 0 {
            clock?.advance(byMilliseconds: advanceMilliseconds)
        }
        switch behavior {
        case .respond(let response):
            return response
        case .fail(let error):
            throw error
        case .gated(let barrier, let phase, let response):
            try await barrier.arriveAndWait(at: phase)
            return response
        }
    }

    func callCount() -> Int { requests.count }
    func recordedRequests() -> [OCRRecognizeRequest] { requests }
}

/// 假翻译处理器：记录请求，按桩返回/抛错/屏障挂起。
private actor FakeTranslationHandler: ScreenshotTranslationHandler {
    enum Behavior {
        case respond(TranslationResponse)
        case fail(PluginError)
        case gated(barrier: TaskBarrier, phase: String, response: TranslationResponse)
    }

    private var behavior: Behavior
    private(set) var requests: [TranslationRequest] = []

    init(behavior: Behavior) {
        self.behavior = behavior
    }

    func setBehavior(_ newBehavior: Behavior) { behavior = newBehavior }

    func invoke(
        _ input: TranslationRequest, context: any OperationContext
    ) async throws -> TranslationResponse {
        requests.append(input)
        switch behavior {
        case .respond(let response):
            return response
        case .fail(let error):
            throw error
        case .gated(let barrier, let phase, let response):
            try await barrier.arriveAndWait(at: phase)
            return response
        }
    }

    func callCount() -> Int { requests.count }
    func recordedRequests() -> [TranslationRequest] { requests }
}

/// 假上传处理器：记录请求/载荷/去重键，按桩返回/抛错/屏障挂起。
private actor FakeUploadHandler: ScreenshotUploadHandler {
    struct RecordedUpload: Equatable {
        let request: UploadRequest
        let payload: Data
        let dedupeKey: String
    }

    enum Behavior {
        case respond(UploadExecutionResult)
        case fail(PluginError)
        case gated(
            barrier: TaskBarrier, phase: String, response: UploadExecutionResult)
    }

    private var behavior: Behavior
    private(set) var uploads: [RecordedUpload] = []

    init(behavior: Behavior) {
        self.behavior = behavior
    }

    func setBehavior(_ newBehavior: Behavior) { behavior = newBehavior }

    func upload(
        _ request: UploadRequest,
        payload: Data,
        historyDedupeKey: String,
        context: any OperationContext
    ) async throws -> UploadExecutionResult {
        uploads.append(RecordedUpload(
            request: request, payload: payload, dedupeKey: historyDedupeKey))
        switch behavior {
        case .respond(let result):
            return result
        case .fail(let error):
            throw error
        case .gated(let barrier, let phase, let result):
            try await barrier.arriveAndWait(at: phase)
            return result
        }
    }

    func callCount() -> Int { uploads.count }
    func recordedUploads() -> [RecordedUpload] { uploads }
}

// MARK: - 测试支撑

/// 枢纽测试支撑：冻结提供方与工厂、配置、时钟桥接。
enum ScreenshotServiceHubTestSupport {
    static let ocrFirstBatch: ProviderID = try! ProviderID("mactool.provider.ocr.apple-vision")
    static let ocrAlternative: ProviderID = try! ProviderID("mactool.provider.ocr.baidu")
    static let translationFirstBatch: ProviderID = try! ProviderID(
        "mactool.provider.translation.apple")
    static let translationAlternative: ProviderID = try! ProviderID(
        "mactool.provider.translation.deepl")
    static let uploadFirstBatch: ProviderID = try! ProviderID(
        "mactool.provider.upload.amazon-s3")
    static let uploadAlternative: ProviderID = try! ProviderID(
        "mactool.provider.upload.aliyun-oss")

    static let accountRef = "cfg-amazon-s3-main"
    static let dedupeKey = "dedupe-upload-1"
    static let payload = Data("fake-image-bytes".utf8)
    static let sha256Empty =
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

    /// 全部首批提供方均已配置（含上传账户引用）。
    static var allConfigured: StaticScreenshotServiceProviderConfigurations {
        StaticScreenshotServiceProviderConfigurations(
            configuring: [ocrFirstBatch, translationFirstBatch, uploadFirstBatch],
            with: ScreenshotProviderConfiguration(accountReference: accountRef))
    }

    /// 手动时钟桥接：虚拟毫秒 → Date（秒级时间戳换算）。
    static func dateClock(_ clock: VirtualClock) -> @Sendable () -> Date {
        { Date(timeIntervalSince1970: Double(clock.currentMilliseconds) / 1_000) }
    }

    static func makeHub(
        configurations: any ScreenshotServiceProviderConfigSeam,
        clock: VirtualClock,
        historyLimit: Int = ScreenshotServiceHub.defaultHistoryLimit,
        panelLimit: Int = ScreenshotServiceHub.defaultPanelLimit
    ) -> ScreenshotServiceHub {
        ScreenshotServiceHub(
            configurations: configurations,
            historyLimit: historyLimit,
            panelLimit: panelLimit,
            clock: dateClock(clock))
    }

    static func ocrRequest() throws -> OCRRecognizeRequest {
        try OCRRecognizeRequest(
            resourceID: ResourceID("res-hub-ocr-1"),
            pixelWidth: 1200, pixelHeight: 800,
            orientation: .up, coordinateSpace: .normalizedTopLeft,
            preferredLanguages: ["zh-Hans"], recognitionMode: .accurate)
    }

    /// 单块单行响应：文本即标记（用于落点与脱敏断言）。
    static func ocrResponse(text: String) throws -> OCRRecognizeResponse {
        let box = try OCRBoundingBox(x: 0, y: 0, width: 0.5, height: 0.5)
        let line = try OCRTextLine(text: text, boundingBox: box, confidence: 0.9)
        let block = try OCRTextBlock(
            text: text, lines: [line], boundingBox: box, confidence: 0.9,
            detectedLanguage: nil)
        return try OCRRecognizeResponse(
            blocks: [block], coordinateSpace: .normalizedTopLeft,
            detectedLanguages: ["zh-Hans"])
    }

    static func translationRequest() throws -> TranslationRequest {
        try TranslationRequest(
            sourceText: "原文标记", sourceLanguage: "zh-Hans",
            targetLanguage: "en", domainHint: nil, terminologyHints: [],
            isStreaming: false)
    }

    static func completedTranslation(text: String) throws -> TranslationResponse {
        try TranslationResponse(
            translatedText: text, detectedSourceLanguage: "zh-Hans",
            completionStatus: .completed, incompleteReason: nil, lastSeq: 0)
    }

    static func incompleteTranslation(text: String) throws -> TranslationResponse {
        try TranslationResponse(
            translatedText: text, detectedSourceLanguage: "zh-Hans",
            completionStatus: .incomplete, incompleteReason: .disconnected, lastSeq: 3)
    }

    static func uploadRequest(accountRef: String = accountRef) throws -> UploadRequest {
        try UploadRequest(
            resourceID: ResourceID("res-hub-upload-1"),
            objectKey: "screenshots/hub-test.png",
            mimeType: "image/png", sha256: sha256Empty,
            byteLength: Int64(payload.count), accountRef: accountRef)
    }

    static func uploadSuccess() throws -> UploadExecutionResult {
        try UploadExecutionResult(outcome: .succeeded(try UploadSuccessResponse(
            objectKey: "screenshots/hub-test.png",
            objectID: "obj-hub-1",
            accessURL: "https://bucket-mactool-test.s3.us-east-1.amazonaws.com/"
                + "screenshots/hub-test.png",
            sha256: sha256Empty,
            historyHint: try UploadHistoryHint(dedupeKey: dedupeKey))))
    }

    static func uploadUnknown() throws -> UploadExecutionResult {
        try UploadExecutionResult(outcome: .unknown(try UploadUnknownResponse(
            objectKey: "screenshots/hub-test.png",
            remoteObjectIDIfKnown: nil, unknownReason: .connectionLost)))
    }

    /// 提取结构化错误并断言类别为 PluginError。
    static func pluginError(
        _ error: Error, file: StaticString = #filePath, line: UInt = #line
    ) -> PluginError? {
        guard let pluginError = error as? PluginError else {
            XCTFail("应为 PluginError，实际：\(error)", file: file, line: line)
            return nil
        }
        return pluginError
    }

    /// 提取错误 details 中的 reason 字段（结构化拒绝口径）。
    static func reason(of error: PluginError) -> String? {
        guard let details = error.details, case .object(let fields) = details,
            case .string(let reason)? = fields["reason"] else { return nil }
        return reason
    }
}

// MARK: - 测试主体

final class ScreenshotServiceHubTests: XCTestCase {
    typealias Support = ScreenshotServiceHubTestSupport

    /// 注册/重复拒绝：同提供方重复注册与跨契约重复占用均以
    /// invalidState + reason=duplicateProvider 结构化拒绝；
    /// 切换到未注册提供方拒绝且不改变当前选择。
    func testDuplicateRegistrationAndUnregisteredSelectionRejected() async throws {
        let clock = VirtualClock()
        let hub = Support.makeHub(configurations: Support.allConfigured, clock: clock)
        let handler = FakeOCRHandler(behavior: .respond(try Support.ocrResponse(text: "你好")))

        try await hub.registerOCR(providerID: Support.ocrFirstBatch, handler: handler)
        let activeProviderNow = await hub.activeProviderID(for: .ocr)
        XCTAssertEqual(activeProviderNow, Support.ocrFirstBatch)

        // 同契约重复注册同一提供方。
        do {
            try await hub.registerOCR(providerID: Support.ocrFirstBatch, handler: handler)
            XCTFail("重复注册应被拒绝")
        } catch {
            let error = try XCTUnwrap(Support.pluginError(error))
            XCTAssertEqual(error.kind, .invalidState)
            XCTAssertEqual(Support.reason(of: error), "duplicateProvider")
        }

        // 跨契约重复占用同一提供方 ID（目录内唯一口径）。
        let translationHandler = FakeTranslationHandler(
            behavior: .respond(try Support.completedTranslation(text: "译文标记")))
        do {
            try await hub.registerTranslation(
                providerID: Support.ocrFirstBatch, handler: translationHandler)
            XCTFail("跨契约重复占用应被拒绝")
        } catch {
            let error = try XCTUnwrap(Support.pluginError(error))
            XCTAssertEqual(error.kind, .invalidState)
            XCTAssertEqual(Support.reason(of: error), "duplicateProvider")
        }

        // 切换到未注册提供方：拒绝且当前选择不变。
        do {
            try await hub.setActiveProvider(Support.ocrAlternative, for: .ocr)
            XCTFail("切换到未注册提供方应被拒绝")
        } catch {
            let error = try XCTUnwrap(Support.pluginError(error))
            XCTAssertEqual(error.kind, .invalidState)
            XCTAssertEqual(Support.reason(of: error), "providerNotRegisteredForContract")
        }
        let activeProviderNow2 = await hub.activeProviderID(for: .ocr)
        XCTAssertEqual(activeProviderNow2, Support.ocrFirstBatch)
        let t54Awaited39 = await hub.registeredProviderIDs(for: .ocr)
        XCTAssertEqual(t54Awaited39, [Support.ocrFirstBatch])
        let t54Awaited38 = await hub.currentInFlightCount
        XCTAssertEqual(t54Awaited38, 0)
    }

    /// 未注册契约调用结构化拒绝：空枢纽三契约均拒绝；
    /// 仅注册 OCR 时翻译/上传仍拒绝，已注册契约不误伤。
    func testUnregisteredContractCallRejected() async throws {
        let clock = VirtualClock()
        let hub = Support.makeHub(configurations: Support.allConfigured, clock: clock)
        let context = try OperationContextFixture.makeContext()

        let t54Awaited37 = await hub.activeProviderID(for: .ocr)
        XCTAssertNil(t54Awaited37)
        do {
            _ = try await hub.recognize(Support.ocrRequest(), context: context)
            XCTFail("未注册 OCR 调用应被拒绝")
        } catch {
            let error = try XCTUnwrap(Support.pluginError(error))
            XCTAssertEqual(error.kind, .dependencyUnavailable)
            XCTAssertEqual(Support.reason(of: error), "providerNotRegisteredForContract")
        }
        do {
            _ = try await hub.translate(Support.translationRequest(), context: context)
            XCTFail("未注册翻译调用应被拒绝")
        } catch {
            let error = try XCTUnwrap(Support.pluginError(error))
            XCTAssertEqual(error.kind, .dependencyUnavailable)
        }

        // 仅注册 OCR：OCR 可达（零误伤），翻译/上传诚实拒绝。
        let ocrHandler = FakeOCRHandler(
            behavior: .respond(try Support.ocrResponse(text: "你好")))
        try await hub.registerOCR(providerID: Support.ocrFirstBatch, handler: ocrHandler)
        _ = try await hub.recognize(Support.ocrRequest(), context: context)
        let t54Awaited36 = await ocrHandler.callCount()
        XCTAssertEqual(t54Awaited36, 1)
        do {
            _ = try await hub.upload(
                Support.uploadRequest(), payload: Support.payload,
                historyDedupeKey: Support.dedupeKey, context: context)
            XCTFail("未注册上传调用应被拒绝")
        } catch {
            let error = try XCTUnwrap(Support.pluginError(error))
            XCTAssertEqual(error.kind, .dependencyUnavailable)
        }
        let t54Awaited35 = await hub.historyCount()
        XCTAssertEqual(t54Awaited35, 1)
    }

    /// 默认选择取目录首批条目：扩展提供方先注册，默认激活者
    /// 仍为首批条目对应提供方（目录序优先于注册序）。
    func testDefaultSelectionPrefersFirstBatchCatalogEntry() async throws {
        let clock = VirtualClock()
        let hub = Support.makeHub(configurations: Support.allConfigured, clock: clock)
        let alternative = FakeOCRHandler(
            behavior: .respond(try Support.ocrResponse(text: "扩展")))
        let firstBatch = FakeOCRHandler(
            behavior: .respond(try Support.ocrResponse(text: "首批")))
        try await hub.registerOCR(providerID: Support.ocrAlternative, handler: alternative)
        try await hub.registerOCR(providerID: Support.ocrFirstBatch, handler: firstBatch)

        let activeProviderNow = await hub.activeProviderID(for: .ocr)
        XCTAssertEqual(activeProviderNow, Support.ocrFirstBatch)
        let registeredIDs = await hub.registeredProviderIDs(for: .ocr)
        XCTAssertEqual(
            registeredIDs,
            [Support.ocrFirstBatch, Support.ocrAlternative])

        let context = try OperationContextFixture.makeContext()
        let response = try await hub.recognize(Support.ocrRequest(), context: context)
        XCTAssertEqual(response.plainText, "首批")
        let t54Awaited34 = await firstBatch.callCount()
        XCTAssertEqual(t54Awaited34, 1)
        let t54Awaited33 = await alternative.callCount()
        XCTAssertEqual(t54Awaited33, 0)
    }

    /// 切换与在途快照：A 挂起屏障期间切换至 B，新调用落 B，
    /// 在途调用以发起快照完成于 A（不串话、历史按完成序记账）。
    func testSwitchAffectsSubsequentCallsInFlightUsesSnapshot() async throws {
        let clock = VirtualClock()
        let hub = Support.makeHub(
            configurations: StaticScreenshotServiceProviderConfigurations(
                configuring: [
                    Support.ocrFirstBatch, Support.ocrAlternative,
                    Support.translationFirstBatch, Support.uploadFirstBatch
                ],
                with: ScreenshotProviderConfiguration(accountReference: Support.accountRef)),
            clock: clock)
        let barrier = TaskBarrier(name: "hub-ocr-gate")
        let handlerA = FakeOCRHandler(behavior: .gated(
            barrier: barrier, phase: "ocr-a",
            response: try Support.ocrResponse(text: "甲")))
        let handlerB = FakeOCRHandler(
            behavior: .respond(try Support.ocrResponse(text: "乙")))
        try await hub.registerOCR(providerID: Support.ocrFirstBatch, handler: handlerA)
        try await hub.registerOCR(providerID: Support.ocrAlternative, handler: handlerB)

        let counter = ResourceCounter()
        counter.acquire(.task, identifier: "hub-inflight-a")
        let context = try OperationContextFixture.makeContext()
        let request = try Support.ocrRequest()
        let inFlightTask = Task {
            try await hub.recognize(request, context: context, entrance: .editor)
        }
        try await barrier.waitForArrivals(1, at: "ocr-a")
        let t54Awaited32 = await hub.currentInFlightCount
        XCTAssertEqual(t54Awaited32, 1)

        // 切换只影响其后发起的调用。
        try await hub.setActiveProvider(Support.ocrAlternative, for: .ocr)
        let resultB = try await hub.recognize(request, context: context, entrance: .finder)
        XCTAssertEqual(resultB.plainText, "乙")
        let t54Awaited31 = await hub.currentInFlightCount
        XCTAssertEqual(t54Awaited31, 1)

        // 放行在途：结果仍取快照提供方 A（不串话）。
        barrier.release(phase: "ocr-a")
        let resultA = try await inFlightTask.value
        counter.release(.task, identifier: "hub-inflight-a")
        XCTAssertEqual(resultA.plainText, "甲")
        let t54Awaited30 = await handlerA.callCount()
        XCTAssertEqual(t54Awaited30, 1)
        let t54Awaited29 = await handlerB.callCount()
        XCTAssertEqual(t54Awaited29, 1)
        let t54Awaited28 = await hub.currentInFlightCount
        XCTAssertEqual(t54Awaited28, 0)

        // 历史按完成序：B 先完成、A 后完成（入口标签随快照）。
        let entries = await hub.historyEntries(for: .ocr)
        XCTAssertEqual(entries.map(\.providerID), [Support.ocrAlternative, Support.ocrFirstBatch])
        XCTAssertEqual(entries.map(\.sequence), [1, 2])
        XCTAssertEqual(entries.map(\.entrance), [.finder, .editor])
        assertNoLeaks(counter)
    }

    /// 三契约转发透传相等：枢纽返回值与假处理器预置 DTO 逐字
    /// 相等，处理器收到的请求与调用方参数逐字一致（含载荷/去重键）。
    func testThreeContractsForwardDtosUnchanged() async throws {
        let clock = VirtualClock()
        let hub = Support.makeHub(configurations: Support.allConfigured, clock: clock)
        let ocrResponse = try Support.ocrResponse(text: "你好")
        let translationResponse = try Support.completedTranslation(text: "译文标记")
        let uploadResult = try Support.uploadSuccess()
        let ocrHandler = FakeOCRHandler(behavior: .respond(ocrResponse))
        let translationHandler = FakeTranslationHandler(behavior: .respond(translationResponse))
        let uploadHandler = FakeUploadHandler(behavior: .respond(uploadResult))
        try await hub.registerOCR(providerID: Support.ocrFirstBatch, handler: ocrHandler)
        try await hub.registerTranslation(
            providerID: Support.translationFirstBatch, handler: translationHandler)
        try await hub.registerUpload(
            providerID: Support.uploadFirstBatch, handler: uploadHandler)

        let context = try OperationContextFixture.makeContext()
        let ocrRequest = try Support.ocrRequest()
        let recognized = try await hub.recognize(ocrRequest, context: context)
        XCTAssertEqual(recognized, ocrResponse)
        let t54Awaited27 = await ocrHandler.recordedRequests()
        XCTAssertEqual(t54Awaited27, [ocrRequest])

        let translationRequest = try Support.translationRequest()
        let translated = try await hub.translate(translationRequest, context: context)
        XCTAssertEqual(translated, translationResponse)
        let t54Awaited26 = await translationHandler.recordedRequests()
        XCTAssertEqual(t54Awaited26, [translationRequest])

        let uploadRequest = try Support.uploadRequest()
        let uploaded = try await hub.upload(
            uploadRequest, payload: Support.payload,
            historyDedupeKey: Support.dedupeKey, context: context)
        XCTAssertEqual(uploaded, uploadResult)
        let recordedUploads = await uploadHandler.recordedUploads()
        XCTAssertEqual(
            recordedUploads,
            [FakeUploadHandler.RecordedUpload(
                request: uploadRequest, payload: Support.payload,
                dedupeKey: Support.dedupeKey)])
    }

    /// 成功历史恰一条/契约（含上传去重键、注入时钟时间戳与耗时）；
    /// 脱敏摘要不含识别/译文正文标记与访问 URL。
    func testSuccessHistoryExactlyOneEachRedacted() async throws {
        let clock = VirtualClock()
        let hub = Support.makeHub(configurations: Support.allConfigured, clock: clock)
        let ocrHandler = FakeOCRHandler(
            behavior: .respond(try Support.ocrResponse(text: "你好")),
            clock: clock, advanceMilliseconds: 120)
        let translationHandler = FakeTranslationHandler(
            behavior: .respond(try Support.completedTranslation(text: "译文标记")))
        let uploadHandler = FakeUploadHandler(
            behavior: .respond(try Support.uploadSuccess()))
        try await hub.registerOCR(providerID: Support.ocrFirstBatch, handler: ocrHandler)
        try await hub.registerTranslation(
            providerID: Support.translationFirstBatch, handler: translationHandler)
        try await hub.registerUpload(
            providerID: Support.uploadFirstBatch, handler: uploadHandler)

        clock.advance(toMilliseconds: 5_000)
        let context = try OperationContextFixture.makeContext()
        _ = try await hub.recognize(Support.ocrRequest(), context: context)
        _ = try await hub.translate(Support.translationRequest(), context: context)
        _ = try await hub.upload(
            Support.uploadRequest(), payload: Support.payload,
            historyDedupeKey: Support.dedupeKey, context: context)

        let t54Awaited25 = await hub.historyCount()
        XCTAssertEqual(t54Awaited25, 3)
        let t54Awaited24 = await hub.historyCount(for: .ocr)
        XCTAssertEqual(t54Awaited24, 1)
        let t54Awaited23 = await hub.historyCount(for: .translation)
        XCTAssertEqual(t54Awaited23, 1)
        let t54Awaited22 = await hub.historyCount(for: .upload)
        XCTAssertEqual(t54Awaited22, 1)

        let entries = await hub.historyEntries()
        let ocrEntry = try XCTUnwrap(entries.first { $0.contractKind == .ocr })
        XCTAssertEqual(ocrEntry.providerID, Support.ocrFirstBatch)
        XCTAssertEqual(ocrEntry.contractID, OCRServiceContract.contractID)
        XCTAssertNil(ocrEntry.dedupeKey)
        // 时间戳取注入时钟（推进后 5120=5000+120）；耗时即推进差。
        XCTAssertEqual(ocrEntry.timestamp, Date(timeIntervalSince1970: 5.12))
        XCTAssertEqual(ocrEntry.durationMilliseconds, 120)
        XCTAssertEqual(ocrEntry.summary, "blocks=1 lines=1 chars=2")
        XCTAssertEqual(ocrEntry.outcomeDescription, "recognized")

        let translationEntry = try XCTUnwrap(
            entries.first { $0.contractKind == .translation })
        XCTAssertEqual(translationEntry.providerID, Support.translationFirstBatch)
        XCTAssertEqual(translationEntry.summary, "chars=4 status=completed lastSeq=0")
        XCTAssertEqual(translationEntry.outcomeDescription, "completed")

        let uploadEntry = try XCTUnwrap(entries.first { $0.contractKind == .upload })
        XCTAssertEqual(uploadEntry.providerID, Support.uploadFirstBatch)
        XCTAssertEqual(uploadEntry.dedupeKey, Support.dedupeKey)
        XCTAssertEqual(uploadEntry.outcomeDescription, "committed")
        XCTAssertTrue(uploadEntry.summary.contains("objectKey=screenshots/hub-test.png"))
        XCTAssertTrue(uploadEntry.summary.contains("objectID=obj-hub-1"))

        // 脱敏：摘要不含正文标记与 URL。
        for entry in entries {
            XCTAssertFalse(entry.summary.contains("你好"))
            XCTAssertFalse(entry.summary.contains("译文标记"))
            XCTAssertFalse(entry.summary.contains("https"))
            XCTAssertFalse(entry.summary.contains(Support.accountRef))
        }

        // 面板同源：三条同序、状态描述一致。
        let panel = await hub.panelItems()
        XCTAssertEqual(panel.map(\.sequence), entries.map(\.sequence))
        XCTAssertEqual(
            panel.map(\.statusDescription), entries.map(\.outcomeDescription))
    }

    /// 失败不入历史：三契约处理器抛结构化错误，枢纽原样上抛，
    /// 历史保持零条、在途归零。
    func testFailureNotRecorded() async throws {
        let clock = VirtualClock()
        let hub = Support.makeHub(configurations: Support.allConfigured, clock: clock)
        try await hub.registerOCR(
            providerID: Support.ocrFirstBatch,
            handler: FakeOCRHandler(behavior: .fail(
                PluginError.businessFailure("假 OCR 失败", retry: .safe))))
        try await hub.registerTranslation(
            providerID: Support.translationFirstBatch,
            handler: FakeTranslationHandler(behavior: .fail(
                PluginError.dependencyUnavailable("假翻译不可用"))))
        try await hub.registerUpload(
            providerID: Support.uploadFirstBatch,
            handler: FakeUploadHandler(behavior: .fail(
                PluginError.businessFailure("假上传拒绝", retry: .never))))

        let context = try OperationContextFixture.makeContext()
        do {
            _ = try await hub.recognize(Support.ocrRequest(), context: context)
            XCTFail("OCR 失败应上抛")
        } catch {
            XCTAssertEqual(try XCTUnwrap(Support.pluginError(error)).kind, .businessFailure)
        }
        do {
            _ = try await hub.translate(Support.translationRequest(), context: context)
            XCTFail("翻译失败应上抛")
        } catch {
            XCTAssertEqual(
                try XCTUnwrap(Support.pluginError(error)).kind, .dependencyUnavailable)
        }
        do {
            _ = try await hub.upload(
                Support.uploadRequest(), payload: Support.payload,
                historyDedupeKey: Support.dedupeKey, context: context)
            XCTFail("上传失败应上抛")
        } catch {
            XCTAssertEqual(try XCTUnwrap(Support.pluginError(error)).kind, .businessFailure)
        }
        let t54Awaited21 = await hub.historyCount()
        XCTAssertEqual(t54Awaited21, 0)
        let t54Awaited20 = await hub.currentInFlightCount
        XCTAssertEqual(t54Awaited20, 0)
    }

    /// 取消不入历史（任务取消协作传播）：屏障挂起的翻译在途
    /// 调用被取消，归一 cancelled、历史零条、在途归零。
    func testTaskCancellationNotRecorded() async throws {
        let clock = VirtualClock()
        let hub = Support.makeHub(configurations: Support.allConfigured, clock: clock)
        let barrier = TaskBarrier(name: "hub-translation-gate")
        let handler = FakeTranslationHandler(behavior: .gated(
            barrier: barrier, phase: "translation",
            response: try Support.completedTranslation(text: "译文标记")))
        try await hub.registerTranslation(
            providerID: Support.translationFirstBatch, handler: handler)

        let counter = ResourceCounter()
        counter.acquire(.task, identifier: "hub-cancelled-translation")
        let context = try OperationContextFixture.makeContext()
        let task = Task {
            try await hub.translate(
                Support.translationRequest(), context: context, entrance: .finder)
        }
        try await barrier.waitForArrivals(1, at: "translation")
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("被取消调用应抛 cancelled")
        } catch {
            let error = try XCTUnwrap(Support.pluginError(error))
            XCTAssertEqual(error.kind, .cancelled)
        }
        counter.release(.task, identifier: "hub-cancelled-translation")
        let t54Awaited19 = await hub.historyCount()
        XCTAssertEqual(t54Awaited19, 0)
        let t54Awaited18 = await hub.currentInFlightCount
        XCTAssertEqual(t54Awaited18, 0)
        assertNoLeaks(counter)
    }

    /// 已取消上下文：调用在触达处理器前结构化拒绝，零调用。
    func testCancelledContextZeroCalls() async throws {
        let clock = VirtualClock()
        let hub = Support.makeHub(configurations: Support.allConfigured, clock: clock)
        let handler = FakeOCRHandler(
            behavior: .respond(try Support.ocrResponse(text: "你好")))
        try await hub.registerOCR(providerID: Support.ocrFirstBatch, handler: handler)

        let context = try OperationContextFixture.makeContext(isCancelled: true)
        do {
            _ = try await hub.recognize(Support.ocrRequest(), context: context)
            XCTFail("已取消上下文应拒绝")
        } catch {
            XCTAssertEqual(try XCTUnwrap(Support.pluginError(error)).kind, .cancelled)
        }
        let t54Awaited17 = await handler.callCount()
        XCTAssertEqual(t54Awaited17, 0)
        let t54Awaited16 = await hub.historyCount()
        XCTAssertEqual(t54Awaited16, 0)
        let t54Awaited15 = await hub.currentInFlightCount
        XCTAssertEqual(t54Awaited15, 0)
    }

    /// 翻译未完成与上传结果未知：结果原样返回调用方，但均不
    /// 记为成功历史（不伪装完整、不冒充 committed）。
    func testIncompleteAndUnknownNotRecorded() async throws {
        let clock = VirtualClock()
        let hub = Support.makeHub(configurations: Support.allConfigured, clock: clock)
        let incomplete = try Support.incompleteTranslation(text: "部分译文")
        let unknown = try Support.uploadUnknown()
        try await hub.registerTranslation(
            providerID: Support.translationFirstBatch,
            handler: FakeTranslationHandler(behavior: .respond(incomplete)))
        try await hub.registerUpload(
            providerID: Support.uploadFirstBatch,
            handler: FakeUploadHandler(behavior: .respond(unknown)))

        let context = try OperationContextFixture.makeContext()
        let translationResult = try await hub.translate(
            Support.translationRequest(), context: context)
        XCTAssertEqual(translationResult, incomplete)
        XCTAssertEqual(translationResult.completionStatus, .incomplete)

        let uploadResult = try await hub.upload(
            Support.uploadRequest(), payload: Support.payload,
            historyDedupeKey: Support.dedupeKey, context: context)
        XCTAssertEqual(uploadResult, unknown)
        XCTAssertEqual(uploadResult.unknownResponse?.allowsAutomaticReplay, false)

        let t54Awaited14 = await hub.historyCount()
        XCTAssertEqual(t54Awaited14, 0)
        let t54Awaited13 = await hub.panelItems().count
        XCTAssertEqual(t54Awaited13, 0)
    }

    /// 历史上限淘汰与面板一致性：上限 3 时 5 次成功仅存最近 3
    /// 条（序号确定性淘汰最旧）；面板为最近 2 条同源投影。
    func testHistoryLimitEvictionAndPanelConsistency() async throws {
        let clock = VirtualClock()
        let hub = Support.makeHub(
            configurations: Support.allConfigured, clock: clock,
            historyLimit: 3, panelLimit: 2)
        let handler = FakeOCRHandler(
            behavior: .respond(try Support.ocrResponse(text: "你好")),
            clock: clock, advanceMilliseconds: 10)
        try await hub.registerOCR(providerID: Support.ocrFirstBatch, handler: handler)

        let context = try OperationContextFixture.makeContext()
        for _ in 0..<5 {
            _ = try await hub.recognize(Support.ocrRequest(), context: context)
        }

        let entries = await hub.historyEntries()
        XCTAssertEqual(entries.map(\.sequence), [3, 4, 5])
        let t54Awaited12 = await hub.historyCount(for: .ocr)
        XCTAssertEqual(t54Awaited12, 3)
        let t54Awaited11 = await hub.historyCount(for: .translation)
        XCTAssertEqual(t54Awaited11, 0)

        let panel = await hub.panelItems()
        XCTAssertEqual(panel.map(\.sequence), [4, 5])
        // 面板与历史同源：逐字段与最近历史条目一致。
        for (item, entry) in zip(panel, entries.suffix(2)) {
            XCTAssertEqual(item.providerID, entry.providerID)
            XCTAssertEqual(item.category, entry.contractKind)
            XCTAssertEqual(item.entrance, entry.entrance)
            XCTAssertEqual(item.timestamp, entry.timestamp)
            XCTAssertEqual(item.statusDescription, entry.outcomeDescription)
            XCTAssertEqual(item.summary, entry.summary)
            XCTAssertEqual(item.durationMilliseconds, entry.durationMilliseconds)
            XCTAssertEqual(item.durationMilliseconds, 10)
        }
    }

    /// 配置缺失零调用：空配置缝隙下 OCR/上传均结构化拒绝
    /// （reason=configurationMissing）且处理器零触达；
    /// 上传账户引用与配置不一致同样零触达拒绝。
    func testMissingConfigurationZeroCalls() async throws {
        let clock = VirtualClock()
        let context = try OperationContextFixture.makeContext()

        let emptyHub = Support.makeHub(
            configurations: StaticScreenshotServiceProviderConfigurations([:]),
            clock: clock)
        let ocrHandler = FakeOCRHandler(
            behavior: .respond(try Support.ocrResponse(text: "你好")))
        let uploadHandler = FakeUploadHandler(
            behavior: .respond(try Support.uploadSuccess()))
        try await emptyHub.registerOCR(
            providerID: Support.ocrFirstBatch, handler: ocrHandler)
        try await emptyHub.registerUpload(
            providerID: Support.uploadFirstBatch, handler: uploadHandler)
        do {
            _ = try await emptyHub.recognize(Support.ocrRequest(), context: context)
            XCTFail("配置缺失应拒绝")
        } catch {
            let error = try XCTUnwrap(Support.pluginError(error))
            XCTAssertEqual(error.kind, .dependencyUnavailable)
            XCTAssertEqual(Support.reason(of: error), "configurationMissing")
        }
        do {
            _ = try await emptyHub.upload(
                Support.uploadRequest(), payload: Support.payload,
                historyDedupeKey: Support.dedupeKey, context: context)
            XCTFail("配置缺失应拒绝")
        } catch {
            let error = try XCTUnwrap(Support.pluginError(error))
            XCTAssertEqual(error.kind, .dependencyUnavailable)
        }
        let t54Awaited10 = await ocrHandler.callCount()
        XCTAssertEqual(t54Awaited10, 0)
        let t54Awaited9 = await uploadHandler.callCount()
        XCTAssertEqual(t54Awaited9, 0)
        let t54Awaited8 = await emptyHub.historyCount()
        XCTAssertEqual(t54Awaited8, 0)

        // 账户引用与配置不一致：权限拒绝、零调用。
        let mismatchHub = Support.makeHub(
            configurations: StaticScreenshotServiceProviderConfigurations(
                configuring: [Support.uploadFirstBatch],
                with: ScreenshotProviderConfiguration(accountReference: "cfg-other")),
            clock: clock)
        let strictUploadHandler = FakeUploadHandler(
            behavior: .respond(try Support.uploadSuccess()))
        try await mismatchHub.registerUpload(
            providerID: Support.uploadFirstBatch, handler: strictUploadHandler)
        do {
            _ = try await mismatchHub.upload(
                Support.uploadRequest(), payload: Support.payload,
                historyDedupeKey: Support.dedupeKey, context: context)
            XCTFail("账户引用不匹配应拒绝")
        } catch {
            let error = try XCTUnwrap(Support.pluginError(error))
            XCTAssertEqual(error.kind, .permissionDenied)
            XCTAssertEqual(Support.reason(of: error), "accountReferenceMismatch")
        }
        let t54Awaited7 = await strictUploadHandler.callCount()
        XCTAssertEqual(t54Awaited7, 0)
        let t54Awaited6 = await mismatchHub.historyCount()
        XCTAssertEqual(t54Awaited6, 0)
    }

    /// 三入口行为一致性（枢纽同实例）：同一请求经 editor/
    /// finder/imageTool 入口结果逐字相等、历史各记一条且仅
    /// 入口标签不同；finder 入口取消不入历史；imageTool 入口
    /// 配置缺失零调用——与另两入口同口径。
    func testEntranceConsistencyAcrossThreeEntrances() async throws {
        let clock = VirtualClock()
        let hub = Support.makeHub(configurations: Support.allConfigured, clock: clock)
        let ocrResponse = try Support.ocrResponse(text: "你好")
        let ocrHandler = FakeOCRHandler(behavior: .respond(ocrResponse))
        let translationHandler = FakeTranslationHandler(
            behavior: .respond(try Support.completedTranslation(text: "译文标记")))
        try await hub.registerOCR(providerID: Support.ocrFirstBatch, handler: ocrHandler)
        try await hub.registerTranslation(
            providerID: Support.translationFirstBatch, handler: translationHandler)

        let context = try OperationContextFixture.makeContext()
        let request = try Support.ocrRequest()
        var results: [OCRRecognizeResponse] = []
        for entrance in ScreenshotServiceEntranceKind.allCases {
            results.append(
                try await hub.recognize(request, context: context, entrance: entrance))
        }
        XCTAssertEqual(results, [ocrResponse, ocrResponse, ocrResponse])
        let t54Awaited5 = await ocrHandler.callCount()
        XCTAssertEqual(t54Awaited5, 3)

        let entries = await hub.historyEntries(for: .ocr)
        XCTAssertEqual(entries.map(\.entrance), [.editor, .finder, .imageTool])
        XCTAssertEqual(Set(entries.map(\.providerID)), [Support.ocrFirstBatch])
        XCTAssertEqual(Set(entries.map(\.summary)), [entries[0].summary])
        let panel = await hub.panelItems()
        XCTAssertEqual(panel.map(\.entrance), [.editor, .finder, .imageTool])

        // finder 入口取消：与另两入口同一不入历史口径。
        let barrier = TaskBarrier(name: "hub-entrance-gate")
        await translationHandler.setBehavior(.gated(
            barrier: barrier, phase: "finder-translation",
            response: try Support.completedTranslation(text: "译文标记")))
        let task = Task {
            try await hub.translate(
                Support.translationRequest(), context: context, entrance: .finder)
        }
        try await barrier.waitForArrivals(1, at: "finder-translation")
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("finder 入口被取消调用应抛 cancelled")
        } catch {
            XCTAssertEqual(try XCTUnwrap(Support.pluginError(error)).kind, .cancelled)
        }
        let t54Awaited4 = await hub.historyCount(for: .translation)
        XCTAssertEqual(t54Awaited4, 0)

        // imageTool 入口配置缺失：零调用拒绝，与另两入口同口径。
        let bareHub = Support.makeHub(
            configurations: StaticScreenshotServiceProviderConfigurations([:]),
            clock: clock)
        let bareUploadHandler = FakeUploadHandler(
            behavior: .respond(try Support.uploadSuccess()))
        try await bareHub.registerUpload(
            providerID: Support.uploadFirstBatch, handler: bareUploadHandler)
        do {
            _ = try await bareHub.upload(
                Support.uploadRequest(), payload: Support.payload,
                historyDedupeKey: Support.dedupeKey, context: context,
                entrance: .imageTool)
            XCTFail("imageTool 入口配置缺失应拒绝")
        } catch {
            let error = try XCTUnwrap(Support.pluginError(error))
            XCTAssertEqual(error.kind, .dependencyUnavailable)
            XCTAssertEqual(Support.reason(of: error), "configurationMissing")
        }
        let t54Awaited3 = await bareUploadHandler.callCount()
        XCTAssertEqual(t54Awaited3, 0)
        let t54Awaited2 = await bareHub.currentInFlightCount
        XCTAssertEqual(t54Awaited2, 0)
        let t54Awaited1 = await hub.currentInFlightCount
        XCTAssertEqual(t54Awaited1, 0)
    }
}
