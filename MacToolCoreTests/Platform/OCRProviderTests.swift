//
// OCRProviderTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T51 首个 OCR Provider 单元测试（docs/plugin-implementation-tasks.md
// T51；冻结契约 T29-01、清单 T29-04）：
// - 坐标换算核心：全部 8 个方向 × 双坐标空间换算表（方向 5–8
//   像素宽高互换断言、归一化 y' = 1 − (y + h)）；
// - Provider 本体：假后端块/行组装与并集矩形、置信度透传（含 nil）、
//   空结果合法、语言/模式透传、取消在触达后端前生效；
// - 结构化拒绝：越界/非有限/负宽高原始观测、空块、置信度越界均
//   拒绝且不产出部分结果；后端错误类别确定且不回显正文标记；
// - 响应 JSON 对 T29 冻结 response schema 校验通过并可往返；
// - T29 规范向量请求可被 Provider 接受（烟雾路径）；结尾资源计数归零。
//
// 自动测试默认离线：识别后端为假实现，严禁真实图像识别，
// 无真实 Task.sleep、无轮询。
//

import CoreTypes
import Foundation
import PlatformServices
import PluginSDK
import ServiceContracts
import XCTest

// MARK: - 假后端

/// 假识别失败：标记只存在于桩内，用于断言 Provider 错误不回显。
private struct FakeOCRFailure: Error, Sendable {
    let marker: String
}

/// 假后端桩行为。
private enum FakeOCRStub: Sendable {
    case blocks([OCRBackendTextBlock])
    case pluginError(PluginError)
    case failing(marker: String)
}

/// 记录请求并按桩返回的假 OCR 后端（actor 保证异步调用安全）。
private actor FakeOCRBackend: OCRRecognitionBackend {
    private var stub: FakeOCRStub
    private(set) var requests: [OCRBackendRequest] = []

    init(stub: FakeOCRStub) {
        self.stub = stub
    }

    func setStub(_ newStub: FakeOCRStub) {
        stub = newStub
    }

    func recognize(_ request: OCRBackendRequest) async throws -> [OCRBackendTextBlock] {
        requests.append(request)
        switch stub {
        case .blocks(let blocks):
            return blocks
        case .pluginError(let error):
            throw error
        case .failing(let marker):
            throw FakeOCRFailure(marker: marker)
        }
    }

    func recordedRequests() -> [OCRBackendRequest] {
        requests
    }
}

// MARK: - 测试支撑

/// OCR Provider 测试支撑：请求构造与原始观测工厂。
enum OCRProviderTestSupport {
    static func makeRequest(
        pixelWidth: Int = 4000,
        pixelHeight: Int = 3000,
        orientation: OCRImageOrientation = .up,
        coordinateSpace: OCRCoordinateSpace = .normalizedTopLeft,
        preferredLanguages: [String] = [],
        recognitionMode: OCRRecognitionMode = .accurate
    ) throws -> OCRRecognizeRequest {
        try OCRRecognizeRequest(
            resourceID: ResourceID("res-ocr-provider-test"),
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            orientation: orientation,
            coordinateSpace: coordinateSpace,
            preferredLanguages: preferredLanguages,
            recognitionMode: recognitionMode
        )
    }

    static func observation(
        _ text: String,
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        confidence: Double? = nil
    ) -> OCRBackendObservation {
        OCRBackendObservation(
            text: text, x: x, y: y, width: width, height: height, confidence: confidence)
    }

    /// 响应 JSON 对冻结 schema 的校验：编码 → JSONValue → schema 无失败，
    /// 且 DTO 解码往返相等。
    static func assertResponseMatchesFrozenSchema(
        _ response: OCRRecognizeResponse,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let data = try JSONEncoder().encode(response)
        let value = try JSONDecoder().decode(JSONValue.self, from: data)
        let failures = OCRServiceContract.responseSchema.validate(value)
        XCTAssertTrue(
            failures.isEmpty, "响应 JSON 应通过冻结 schema，失败：\(failures)",
            file: file, line: line)
        let decoded = try JSONDecoder().decode(OCRRecognizeResponse.self, from: data)
        XCTAssertEqual(decoded, response, "响应 DTO 往返不一致", file: file, line: line)
    }

    static func pluginError(
        _ error: Error, file: StaticString = #filePath, line: UInt = #line
    ) -> PluginError? {
        guard let pluginError = error as? PluginError else {
            XCTFail("应为 PluginError，实际：\(error)", file: file, line: line)
            return nil
        }
        return pluginError
    }
}

// MARK: - 坐标换算核心

final class OCRCoordinateConversionTests: XCTestCase {
    typealias Support = OCRProviderTestSupport

    /// 八方向 × 双坐标空间换算表：归一化换算与方向无关；
    /// 像素换算在方向 5–8 时宽高互换（请求 4000×3000）。
    func testAllOrientationsBothCoordinateSpaces() throws {
        // Vision 口径原始观测：归一化、左下角原点。
        let raw = Support.observation("x", x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        for orientation in OCRImageOrientation.allCases {
            let oriented = try OCRCoordinateConverter.orientedPixelSize(
                pixelWidth: 4000, pixelHeight: 3000, orientation: orientation)
            if orientation.swapsDimensions {
                XCTAssertEqual(oriented.width, 3000, "\(orientation)")
                XCTAssertEqual(oriented.height, 4000, "\(orientation)")
            } else {
                XCTAssertEqual(oriented.width, 4000, "\(orientation)")
                XCTAssertEqual(oriented.height, 3000, "\(orientation)")
            }

            // 归一化左上角原点：x 不变，y' = 1 − (0.25 + 0.5) = 0.25，宽高不变。
            let normalizedRequest = try Support.makeRequest(
                orientation: orientation, coordinateSpace: .normalizedTopLeft)
            let normalized = try OCRCoordinateConverter.convert(raw, request: normalizedRequest)
            XCTAssertEqual(normalized.x, 0.25, accuracy: 1e-9, "\(orientation)")
            XCTAssertEqual(normalized.y, 0.25, accuracy: 1e-9, "\(orientation)")
            XCTAssertEqual(normalized.width, 0.5, accuracy: 1e-9, "\(orientation)")
            XCTAssertEqual(normalized.height, 0.5, accuracy: 1e-9, "\(orientation)")

            // 像素左上角原点：按定向后宽高缩放。
            let pixelRequest = try Support.makeRequest(
                orientation: orientation, coordinateSpace: .pixelTopLeft)
            let pixel = try OCRCoordinateConverter.convert(raw, request: pixelRequest)
            if orientation.swapsDimensions {
                // 定向尺寸 3000×4000：x=750, y=1000, w=1500, h=2000。
                XCTAssertEqual(pixel.x, 750, accuracy: 1e-9, "\(orientation)")
                XCTAssertEqual(pixel.y, 1000, accuracy: 1e-9, "\(orientation)")
                XCTAssertEqual(pixel.width, 1500, accuracy: 1e-9, "\(orientation)")
                XCTAssertEqual(pixel.height, 2000, accuracy: 1e-9, "\(orientation)")
            } else {
                // 定向尺寸 4000×3000：x=1000, y=750, w=2000, h=1500。
                XCTAssertEqual(pixel.x, 1000, accuracy: 1e-9, "\(orientation)")
                XCTAssertEqual(pixel.y, 750, accuracy: 1e-9, "\(orientation)")
                XCTAssertEqual(pixel.width, 2000, accuracy: 1e-9, "\(orientation)")
                XCTAssertEqual(pixel.height, 1500, accuracy: 1e-9, "\(orientation)")
            }
        }
    }

    /// 非对称观测在双空间的换算（含像素空间方向 5 与 8 的互换差异点）。
    func testAsymmetricObservationConversion() throws {
        // 左下原点 (0.125, 0.375, 0.25, 0.125) → 左上 y' = 1 − 0.5 = 0.5。
        let raw = Support.observation("x", x: 0.125, y: 0.375, width: 0.25, height: 0.125)
        let normalizedRequest = try Support.makeRequest(coordinateSpace: .normalizedTopLeft)
        let normalized = try OCRCoordinateConverter.convert(raw, request: normalizedRequest)
        XCTAssertEqual(normalized.x, 0.125, accuracy: 1e-9)
        XCTAssertEqual(normalized.y, 0.5, accuracy: 1e-9)
        XCTAssertEqual(normalized.width, 0.25, accuracy: 1e-9)
        XCTAssertEqual(normalized.height, 0.125, accuracy: 1e-9)

        // 方向 6（互换）：定向 3000×4000 → x=375, y=2000, w=750, h=500。
        let swappedRequest = try Support.makeRequest(
            orientation: .right, coordinateSpace: .pixelTopLeft)
        let swapped = try OCRCoordinateConverter.convert(raw, request: swappedRequest)
        XCTAssertEqual(swapped.x, 375, accuracy: 1e-9)
        XCTAssertEqual(swapped.y, 2000, accuracy: 1e-9)
        XCTAssertEqual(swapped.width, 750, accuracy: 1e-9)
        XCTAssertEqual(swapped.height, 500, accuracy: 1e-9)
    }

    /// 越界/非有限/负宽高原始观测结构化拒绝（逐项原因码）。
    func testInvalidRawObservationsRejected() throws {
        let width = 800
        let height = 600
        func convert(
            _ raw: OCRBackendObservation
        ) throws -> OCRBoundingBox {
            try OCRCoordinateConverter.convert(
                raw, to: .normalizedTopLeft,
                orientedPixelWidth: width, orientedPixelHeight: height)
        }
        // 非有限。
        XCTAssertThrowsError(
            try convert(Support.observation("x", x: .nan, y: 0, width: 0.5, height: 0.5))
        ) { error in
            XCTAssertEqual(
                error as? OCRCoordinateConversionError, .nonFinite(field: "x"))
        }
        XCTAssertThrowsError(
            try convert(Support.observation("x", x: 0, y: 0, width: .infinity, height: 0.5))
        ) { error in
            XCTAssertEqual(
                error as? OCRCoordinateConversionError, .nonFinite(field: "width"))
        }
        // 负宽高。
        XCTAssertThrowsError(
            try convert(Support.observation("x", x: 0, y: 0, width: -0.5, height: 0.5))
        ) { error in
            XCTAssertEqual(
                error as? OCRCoordinateConversionError, .negativeSize(field: "width"))
        }
        XCTAssertThrowsError(
            try convert(Support.observation("x", x: 0, y: 0, width: 0.5, height: -0.25))
        ) { error in
            XCTAssertEqual(
                error as? OCRCoordinateConversionError, .negativeSize(field: "height"))
        }
        // 越界：x 超界、右边缘超界、上边缘超界、宽本身超界、负坐标。
        XCTAssertThrowsError(
            try convert(Support.observation("x", x: 1.25, y: 0, width: 0.5, height: 0.5))
        ) { error in
            XCTAssertEqual(
                error as? OCRCoordinateConversionError, .outOfRange(field: "x"))
        }
        XCTAssertThrowsError(
            try convert(Support.observation("x", x: 0.75, y: 0, width: 0.5, height: 0.5))
        ) { error in
            XCTAssertEqual(
                error as? OCRCoordinateConversionError, .outOfRange(field: "x+width"))
        }
        XCTAssertThrowsError(
            try convert(Support.observation("x", x: 0, y: 0.75, width: 0.5, height: 0.5))
        ) { error in
            XCTAssertEqual(
                error as? OCRCoordinateConversionError, .outOfRange(field: "y+height"))
        }
        XCTAssertThrowsError(
            try convert(Support.observation("x", x: 0, y: 0, width: 1.5, height: 0.5))
        ) { error in
            XCTAssertEqual(
                error as? OCRCoordinateConversionError, .outOfRange(field: "width"))
        }
        XCTAssertThrowsError(
            try convert(Support.observation("x", x: -0.25, y: 0, width: 0.5, height: 0.5))
        ) { error in
            XCTAssertEqual(
                error as? OCRCoordinateConversionError, .outOfRange(field: "x"))
        }
        // 定向像素尺寸非正。
        let valid = Support.observation("x", x: 0, y: 0, width: 0.5, height: 0.5)
        XCTAssertThrowsError(try OCRCoordinateConverter.convert(
            valid, to: .pixelTopLeft, orientedPixelWidth: 0, orientedPixelHeight: height)) { error in
            XCTAssertEqual(
                error as? OCRCoordinateConversionError,
                .invalidPixelDimension(field: "orientedPixelWidth"))
        }
        // 并集空输入。
        XCTAssertThrowsError(try OCRCoordinateConverter.union(of: [])) { error in
            XCTAssertEqual(
                error as? OCRCoordinateConversionError, .emptyUnion)
        }
        // 合法边界观测可换算：右/上边缘恰为 1。
        let edge = try convert(
            Support.observation("x", x: 0.5, y: 0.5, width: 0.5, height: 0.5))
        XCTAssertEqual(edge.y, 0, accuracy: 1e-9)
    }
}

// MARK: - Provider 本体

final class AppleVisionOCRProviderTests: XCTestCase {
    typealias Support = OCRProviderTestSupport

    /// Provider 身份与冻结清单单一事实源一致 + 服务定义取冻结常量。
    func testProviderIdentityMatchesFrozenCatalog() throws {
        XCTAssertEqual(
            AppleVisionOCRProvider.providerID.rawValue, "mactool.provider.ocr.apple-vision")
        XCTAssertEqual(
            AppleVisionOCRProvider.capabilityID.rawValue, "vision.recognize")
        let entry = try XCTUnwrap(AppleVisionOCRProvider.catalogEntry)
        XCTAssertEqual(entry.providerID, AppleVisionOCRProvider.providerID)
        XCTAssertEqual(entry.deliveryTaskID, "T51")
        XCTAssertEqual(entry.contractID, OCRServiceContract.contractID)
        XCTAssertEqual(entry.declaredCapabilities, [AppleVisionOCRProvider.capabilityID])

        let definition = AppleVisionOCRProvider.makeDefinition()
        XCTAssertEqual(definition.contractID, OCRServiceContract.contractID)
        XCTAssertEqual(definition.contractVersion, OCRServiceContract.contractVersion)
        XCTAssertEqual(definition.methodID, OCRServiceContract.methodID)
        XCTAssertEqual(definition.effect, OCRServiceContract.effect)
        XCTAssertEqual(definition.inputSchema, OCRServiceContract.requestSchema)
        XCTAssertEqual(definition.outputSchema, OCRServiceContract.responseSchema)
    }

    /// 块/行组装：块含行、行矩形取文本观测 bounds、块矩形为行并集，
    /// 块文本换行连接，块置信度取最小行值，nil 置信度透传。
    func testBlockLineAssemblyAndConfidence() async throws {
        let counter = ResourceCounter()
        counter.acquire(.task, identifier: "ocr-provider-assembly")
        // 行1 Vision (0.125, 0.5, 0.25, 0.125) → 左上 y'=0.375
        // 行2 Vision (0.25, 0.25, 0.5, 0.125) → 左上 y'=0.625
        let backend = FakeOCRBackend(stub: .blocks([
            OCRBackendTextBlock(observations: [
                Support.observation("你好", x: 0.125, y: 0.5, width: 0.25, height: 0.125, confidence: 0.75),
                Support.observation("世界", x: 0.25, y: 0.25, width: 0.5, height: 0.125, confidence: 0.5)
            ]),
            OCRBackendTextBlock(observations: [
                Support.observation("Hello", x: 0.125, y: 0.125, width: 0.25, height: 0.125, confidence: nil)
            ])
        ]))
        let provider = AppleVisionOCRProvider(backend: backend)
        let request = try Support.makeRequest(
            preferredLanguages: ["zh-Hans", "en"], recognitionMode: .accurate)
        let context = try OperationContextFixture.makeContext()
        let response = try await provider.invoke(request, context: context)
        counter.release(.task, identifier: "ocr-provider-assembly")

        XCTAssertEqual(response.coordinateSpace, .normalizedTopLeft)
        XCTAssertEqual(response.blocks.count, 2)
        let first = try XCTUnwrap(response.blocks.first)
        XCTAssertEqual(first.text, "你好\n世界")
        XCTAssertEqual(first.lines.count, 2)
        XCTAssertEqual(first.lines[0].text, "你好")
        XCTAssertEqual(first.lines[0].confidence, 0.75)
        XCTAssertEqual(first.lines[0].boundingBox.x, 0.125, accuracy: 1e-9)
        XCTAssertEqual(first.lines[0].boundingBox.y, 0.375, accuracy: 1e-9)
        XCTAssertEqual(first.lines[1].text, "世界")
        XCTAssertEqual(first.lines[1].confidence, 0.5)
        // 块矩形 = 行矩形并集：x∈[0.125, 0.75]，y∈[0.375, 0.75]。
        XCTAssertEqual(first.boundingBox.x, 0.125, accuracy: 1e-9)
        XCTAssertEqual(first.boundingBox.y, 0.375, accuracy: 1e-9)
        XCTAssertEqual(first.boundingBox.width, 0.625, accuracy: 1e-9)
        XCTAssertEqual(first.boundingBox.height, 0.375, accuracy: 1e-9)
        XCTAssertEqual(first.confidence, 0.5)
        XCTAssertNil(first.detectedLanguage)

        let second = try XCTUnwrap(response.blocks.last)
        XCTAssertEqual(second.text, "Hello")
        XCTAssertNil(second.lines[0].confidence)
        XCTAssertNil(second.confidence)
        XCTAssertEqual(response.plainText, "你好\n世界\nHello")
        XCTAssertEqual(response.detectedLanguages, [])

        // 语言/模式透传到后端选项（请求原样）。
        let recorded = await backend.recordedRequests()
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded.first?.resourceID, request.resourceID)
        XCTAssertEqual(recorded.first?.pixelWidth, request.pixelWidth)
        XCTAssertEqual(recorded.first?.pixelHeight, request.pixelHeight)
        XCTAssertEqual(recorded.first?.orientation, request.orientation)
        XCTAssertEqual(recorded.first?.preferredLanguages, ["zh-Hans", "en"])
        XCTAssertEqual(recorded.first?.recognitionMode, .accurate)

        try Support.assertResponseMatchesFrozenSchema(response)
        assertNoLeaks(counter)
    }

    /// 空结果合法：后端无块时返回空块响应（坐标空间与请求一致）。
    func testEmptyResultIsLegal() async throws {
        let provider = AppleVisionOCRProvider(backend: FakeOCRBackend(stub: .blocks([])))
        let request = try Support.makeRequest(coordinateSpace: .pixelTopLeft)
        let context = try OperationContextFixture.makeContext()
        let response = try await provider.invoke(request, context: context)
        XCTAssertEqual(response.blocks, [])
        XCTAssertEqual(response.coordinateSpace, .pixelTopLeft)
        XCTAssertEqual(response.plainText, "")
        try Support.assertResponseMatchesFrozenSchema(response)
        // 亦与 T29 空结果向量在归一化空间一致。
        let normalized = try await provider.invoke(
            try Support.makeRequest(coordinateSpace: .normalizedTopLeft),
            context: context)
        XCTAssertEqual(normalized, try OCRCanonicalVectors.emptyResponse())
    }

    /// 越界原始观测拒绝且不产出部分结果（先行合法块不构成部分响应）；
    /// 空块与置信度越界同样结构化拒绝。
    func testInvalidObservationsRejectedNoPartialResult() async throws {
        let validBlock = OCRBackendTextBlock(observations: [
            Support.observation("ok", x: 0.125, y: 0.125, width: 0.25, height: 0.125, confidence: 0.9)
        ])
        let outOfBoundsBlock = OCRBackendTextBlock(observations: [
            Support.observation("bad", x: 0.75, y: 0, width: 0.5, height: 0.5)
        ])
        let backend = FakeOCRBackend(stub: .blocks([validBlock, outOfBoundsBlock]))
        let provider = AppleVisionOCRProvider(backend: backend)
        let request = try Support.makeRequest()
        let context = try OperationContextFixture.makeContext()
        do {
            _ = try await provider.invoke(request, context: context)
            XCTFail("越界原始观测应被拒绝")
        } catch {
            let pluginError = try XCTUnwrap(Support.pluginError(error))
            XCTAssertEqual(pluginError.kind, .businessFailure)
            XCTAssertEqual(pluginError.retry, .never)
        }

        // 空块（无行观测）拒绝。
        await backend.setStub(.blocks([OCRBackendTextBlock(observations: [])]))
        do {
            _ = try await provider.invoke(request, context: context)
            XCTFail("空块应被拒绝")
        } catch {
            let pluginError = try XCTUnwrap(Support.pluginError(error))
            XCTAssertEqual(pluginError.kind, .businessFailure)
        }

        // 置信度越界经契约 DTO 复检拒绝。
        await backend.setStub(.blocks([
            OCRBackendTextBlock(observations: [
                Support.observation("x", x: 0, y: 0, width: 0.5, height: 0.5, confidence: 1.5)
            ])
        ]))
        do {
            _ = try await provider.invoke(request, context: context)
            XCTFail("置信度越界应被拒绝")
        } catch {
            let pluginError = try XCTUnwrap(Support.pluginError(error))
            XCTAssertEqual(pluginError.kind, .businessFailure)
        }

        // 文本为空经契约 DTO 复检拒绝。
        await backend.setStub(.blocks([
            OCRBackendTextBlock(observations: [
                Support.observation("", x: 0, y: 0, width: 0.5, height: 0.5)
            ])
        ]))
        do {
            _ = try await provider.invoke(request, context: context)
            XCTFail("空文本应被契约复检拒绝")
        } catch {
            let pluginError = try XCTUnwrap(Support.pluginError(error))
            XCTAssertEqual(pluginError.kind, .businessFailure)
        }
    }

    /// 后端错误映射：结构化错误原样透传、通用失败归一为确定类别，
    /// 错误文本不回显后端标记（模拟图像正文泄漏面）。
    func testBackendErrorMapping() async throws {
        let request = try Support.makeRequest()
        let context = try OperationContextFixture.makeContext()

        let structured = FakeOCRBackend(stub: .pluginError(
            PluginError.dependencyUnavailable("OCR 识别框架不可用")))
        let structuredProvider = AppleVisionOCRProvider(backend: structured)
        do {
            _ = try await structuredProvider.invoke(request, context: context)
            XCTFail("应透传后端结构化错误")
        } catch {
            let pluginError = try XCTUnwrap(Support.pluginError(error))
            XCTAssertEqual(pluginError.kind, .dependencyUnavailable)
            XCTAssertEqual(pluginError.code, ReservedRPCCode.dependencyUnavailable)
        }

        let marker = "图像正文标记-不应回显"
        let failing = FakeOCRBackend(stub: .failing(marker: marker))
        let failingProvider = AppleVisionOCRProvider(backend: failing)
        do {
            _ = try await failingProvider.invoke(request, context: context)
            XCTFail("通用后端失败应被映射")
        } catch {
            let pluginError = try XCTUnwrap(Support.pluginError(error))
            XCTAssertEqual(pluginError.kind, .businessFailure)
            XCTAssertFalse(pluginError.message.contains(marker))
            XCTAssertFalse(pluginError.description.contains(marker))
        }
    }

    /// 取消在触达后端前生效：已取消上下文直接拒绝，后端零调用。
    func testCancellationBeforeBackend() async throws {
        let backend = FakeOCRBackend(stub: .blocks([]))
        let provider = AppleVisionOCRProvider(backend: backend)
        let request = try Support.makeRequest()
        let context = try OperationContextFixture.makeContext(isCancelled: true)
        do {
            _ = try await provider.invoke(request, context: context)
            XCTFail("已取消上下文应拒绝")
        } catch {
            let pluginError = try XCTUnwrap(Support.pluginError(error))
            XCTAssertEqual(pluginError.kind, .cancelled)
        }
        let recorded = await backend.recordedRequests()
        XCTAssertEqual(recorded.count, 0)
    }

    /// T29 规范向量请求可被 Provider 接受（烟雾路径）：
    /// 横屏归一化向量（方向 6）与竖屏像素向量（方向 8）各一次，
    /// 并核对像素空间下方向 8 的宽高互换换算。
    func testCanonicalVectorRequestsAccepted() async throws {
        let context = try OperationContextFixture.makeContext()

        // 横屏向量：4032×3024、方向 6、归一化、zh-Hans+en、accurate。
        let landscapeBackend = FakeOCRBackend(stub: .blocks([
            OCRBackendTextBlock(observations: [
                Support.observation("你好世界", x: 0.1, y: 0.7, width: 0.4, height: 0.1, confidence: 0.95)
            ])
        ]))
        let landscapeProvider = AppleVisionOCRProvider(backend: landscapeBackend)
        let landscapeRequest = try OCRCanonicalVectors.landscapeRequest()
        let landscapeResponse = try await landscapeProvider.invoke(
            landscapeRequest, context: context)
        XCTAssertEqual(landscapeResponse.coordinateSpace, .normalizedTopLeft)
        XCTAssertEqual(landscapeResponse.blocks.first?.text, "你好世界")
        // Vision y=0.7 高 0.1 → 左上 y' = 1 − 0.8 = 0.2。
        XCTAssertEqual(
            landscapeResponse.blocks.first?.boundingBox.y ?? -1, 0.2, accuracy: 1e-9)
        try Support.assertResponseMatchesFrozenSchema(landscapeResponse)
        let landscapeRecorded = await landscapeBackend.recordedRequests()
        XCTAssertEqual(landscapeRecorded.first?.preferredLanguages, ["zh-Hans", "en"])
        XCTAssertEqual(landscapeRecorded.first?.recognitionMode, .accurate)
        XCTAssertEqual(landscapeRecorded.first?.orientation, .right)

        // 竖屏向量：3024×4032 存储、方向 8、像素、en、fast。
        // 定向后尺寸互换为 4032×3024：像素 = 归一化 × (4032, 3024)。
        let portraitBackend = FakeOCRBackend(stub: .blocks([
            OCRBackendTextBlock(observations: [
                Support.observation("Hello", x: 0.25, y: 0.25, width: 0.5, height: 0.25, confidence: 0.9)
            ])
        ]))
        let portraitProvider = AppleVisionOCRProvider(backend: portraitBackend)
        let portraitRequest = try OCRCanonicalVectors.portraitRotatedRequest()
        let portraitResponse = try await portraitProvider.invoke(
            portraitRequest, context: context)
        XCTAssertEqual(portraitResponse.coordinateSpace, .pixelTopLeft)
        let box = try XCTUnwrap(portraitResponse.blocks.first?.boundingBox)
        XCTAssertEqual(box.x, 1008, accuracy: 1e-9)
        XCTAssertEqual(box.y, 1512, accuracy: 1e-9)
        XCTAssertEqual(box.width, 2016, accuracy: 1e-9)
        XCTAssertEqual(box.height, 756, accuracy: 1e-9)
        try Support.assertResponseMatchesFrozenSchema(portraitResponse)
        let portraitRecorded = await portraitBackend.recordedRequests()
        XCTAssertEqual(portraitRecorded.first?.preferredLanguages, ["en"])
        XCTAssertEqual(portraitRecorded.first?.recognitionMode, .fast)
        XCTAssertEqual(portraitRecorded.first?.orientation, .left)
    }
}
