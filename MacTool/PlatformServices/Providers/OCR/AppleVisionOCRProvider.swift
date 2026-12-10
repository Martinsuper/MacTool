//
// AppleVisionOCRProvider.swift
// MacTool 插件平台 · PlatformServices 模块 · Providers/OCR
//
// 首个 OCR Provider（T51，docs/plugin-implementation-tasks.md T51；
// 冻结清单 T29-04 ProviderCatalog 首批条目）：
// - ProviderID `mactool.provider.ocr.apple-vision`、能力
//   `vision.recognize`，与冻结条目单一事实源一致（测试交叉核对）；
// - 经注入的后端缝隙（`OCRRecognitionBackend`）执行识别，请求语言
//   与识别模式透传到后端选项；真实 Vision 适配见同目录
//   AppleVisionOCRBackend.swift（宿主装配时注入，本文件只依赖缝隙）；
// - 后端原始行观测映射为契约块/行层级：行矩形取其文本观测 bounds
//   换算结果，块矩形为其行矩形并集，块文本为行文本换行连接，块
//   置信度取行置信度最小值（任一行无置信度则块置信度为空）；
//   置信度透传可空，不臆造检测语言；
// - 空结果合法返回空块响应；响应经契约 DTO 构造全量复检（坐标
//   空间与方向、像素正数、语言标签、去重规则全部沿用 DTO 既有
//   口径），越界原始观测、空块、契约校验失败一律结构化拒绝，
//   不产出部分结果；
// - 后端错误映射为结构化 `PluginError`（类别确定）：已结构化的
//   后端错误原样透传，取消映射为 cancelled，其余失败映射为
//   businessFailure；错误文本绝不回显图像正文或后端原始描述。
//
// 模块边界：本文件只允许 import PluginSDK 与 Foundation。
//
// swiftlint:disable force_try
// 理由：提供方与能力标识均为冻结目录字面量，构造失败属编程错误。

import Foundation
import PluginSDK

/// 传给后端缝隙的识别选项：请求字段原样透传，不增删、不改写。
public struct OCRBackendRequest: Sendable, Hashable {
    /// 图像资源句柄（宿主资源，不等于文件路径）。
    public let resourceID: ResourceID
    /// 存储像素宽（请求原始值；定向互换由后端/换算层处理）。
    public let pixelWidth: Int
    /// 存储像素高（请求原始值）。
    public let pixelHeight: Int
    /// EXIF 方向（1...8）。
    public let orientation: OCRImageOrientation
    /// 期望语言标签列表；空数组表示自动检测。
    public let preferredLanguages: [String]
    /// 识别模式（准确/快速）。
    public let recognitionMode: OCRRecognitionMode

    /// 由契约请求构造：语言列表、模式、尺寸与方向全部透传。
    public init(request: OCRRecognizeRequest) {
        resourceID = request.resourceID
        pixelWidth = request.pixelWidth
        pixelHeight = request.pixelHeight
        orientation = request.orientation
        preferredLanguages = request.preferredLanguages
        recognitionMode = request.recognitionMode
    }

    /// 公开构造（后端测试替身与宿主桥接用）。
    public init(
        resourceID: ResourceID,
        pixelWidth: Int,
        pixelHeight: Int,
        orientation: OCRImageOrientation,
        preferredLanguages: [String],
        recognitionMode: OCRRecognitionMode
    ) {
        self.resourceID = resourceID
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.orientation = orientation
        self.preferredLanguages = preferredLanguages
        self.recognitionMode = recognitionMode
    }
}

/// OCR 识别后端缝隙：真实 Vision 适配与测试假后端均实现此协议。
/// 实现只接收已完成契约校验的请求选项，返回 Vision 口径原始块。
public protocol OCRRecognitionBackend: Sendable {
    /// 执行一次识别；失败抛错（`PluginError` 透传，其余归一映射）。
    func recognize(_ request: OCRBackendRequest) async throws -> [OCRBackendTextBlock]
}

/// Apple Vision 本地 OCR Provider（T51 首批冻结条目）。
public struct AppleVisionOCRProvider: ServiceProvider {
    public typealias Input = OCRRecognizeRequest
    public typealias Output = OCRRecognizeResponse

    /// 冻结 ProviderID（与 ProviderCatalog T51 条目一致，测试交叉核对）。
    public static let providerID = try! ProviderID("mactool.provider.ocr.apple-vision")
    /// 冻结声明能力（与清单条目一致）。
    public static let capabilityID = try! CapabilityID("vision.recognize")

    /// 冻结清单中的本条目（单一事实源查找；缺失即装配错误）。
    public static var catalogEntry: ProviderCatalogEntry? {
        FrozenServiceProviderList.frozen.entry(providerID: providerID)
    }

    /// 类型化服务定义：契约 ID/版本/方法/模式/效应全部取冻结常量。
    public static func makeDefinition() -> ServiceDefinition<OCRRecognizeRequest, OCRRecognizeResponse> {
        ServiceDefinition(
            contractID: OCRServiceContract.contractID,
            contractVersion: OCRServiceContract.contractVersion,
            methodID: OCRServiceContract.methodID,
            inputSchema: OCRServiceContract.requestSchema,
            outputSchema: OCRServiceContract.responseSchema,
            effect: OCRServiceContract.effect
        )
    }

    private let backend: any OCRRecognitionBackend

    /// 公开构造：注入识别后端（真实适配或测试假后端）。
    public init(backend: any OCRRecognitionBackend) {
        self.backend = backend
    }

    /// 执行识别：取消检查 → 后端识别 → 映射与 DTO 全量复检。
    public func invoke(
        _ input: OCRRecognizeRequest,
        context: any OperationContext
    ) async throws -> OCRRecognizeResponse {
        try context.checkCancellation()
        let operationID = context.identity.operationID
        let backendBlocks: [OCRBackendTextBlock]
        do {
            backendBlocks = try await backend.recognize(OCRBackendRequest(request: input))
        } catch let error as PluginError {
            // 后端已结构化的错误（如适配层 dependencyUnavailable）原样透传。
            throw error
        } catch is CancellationError {
            throw PluginError.cancelled("OCR 识别已取消", operationID: operationID)
        } catch {
            // 固定文案映射：绝不回显后端原始描述（可能含图像正文/路径）。
            throw PluginError.businessFailure(
                "OCR 识别失败",
                retry: .safe,
                operationID: operationID
            )
        }
        try context.checkCancellation()
        return try Self.response(
            from: backendBlocks,
            request: input,
            operationID: operationID
        )
    }

    /// 原始块 → 契约响应映射：逐行换算、逐块组装，最后经契约 DTO
    /// 构造全量复检。任一观测越界/非有限/负宽高、空块、置信度或
    /// 文本不合契约即结构化拒绝，不产出部分结果。
    public static func response(
        from backendBlocks: [OCRBackendTextBlock],
        request: OCRRecognizeRequest,
        operationID: OperationID? = nil
    ) throws -> OCRRecognizeResponse {
        do {
            var blocks: [OCRTextBlock] = []
            blocks.reserveCapacity(backendBlocks.count)
            for backendBlock in backendBlocks {
                guard !backendBlock.observations.isEmpty else {
                    throw OCRCoordinateConversionError.emptyBlock
                }
                var lines: [OCRTextLine] = []
                lines.reserveCapacity(backendBlock.observations.count)
                for observation in backendBlock.observations {
                    let boundingBox = try OCRCoordinateConverter.convert(
                        observation,
                        request: request
                    )
                    lines.append(try OCRTextLine(
                        text: observation.text,
                        boundingBox: boundingBox,
                        confidence: observation.confidence
                    ))
                }
                // 块矩形为其行矩形并集；块文本为行文本按序换行连接；
                // 块置信度取最小行置信度（任一行为空则块为空）。
                let blockBox = try OCRCoordinateConverter.union(of: lines.map(\.boundingBox))
                let blockConfidence: Double? = lines.contains(where: { $0.confidence == nil })
                    ? nil
                    : lines.compactMap(\.confidence).min()
                blocks.append(try OCRTextBlock(
                    text: lines.map(\.text).joined(separator: "\n"),
                    lines: lines,
                    boundingBox: blockBox,
                    confidence: blockConfidence,
                    detectedLanguage: nil
                ))
            }
            return try OCRRecognizeResponse(
                blocks: blocks,
                coordinateSpace: request.coordinateSpace,
                detectedLanguages: []
            )
        } catch let error as PluginError {
            throw error
        } catch let error as OCRCoordinateConversionError {
            throw invalidResult(
                field: field(of: error),
                reason: reason(of: error),
                operationID: operationID
            )
        } catch let error as OCRContractError {
            throw invalidResult(
                field: field(of: error),
                reason: reason(of: error),
                operationID: operationID
            )
        }
    }

    /// 契约不合规结果：固定 businessFailure 类别，details 只含
    /// 字段名与原因码（不含文本、坐标数值与后端原文）。
    private static func invalidResult(
        field: String,
        reason: String,
        operationID: OperationID?
    ) -> PluginError {
        PluginError.businessFailure(
            "OCR 结果不符合契约",
            retry: .never,
            operationID: operationID,
            details: .object([
                "field": .string(field),
                "reason": .string(reason)
            ])
        )
    }

    private static func field(of error: OCRCoordinateConversionError) -> String {
        switch error {
        case .nonFinite(let field): return field
        case .negativeSize(let field): return field
        case .outOfRange(let field): return field
        case .invalidPixelDimension(let field): return field
        case .emptyUnion: return "blocks"
        case .emptyBlock: return "blocks"
        }
    }

    private static func reason(of error: OCRCoordinateConversionError) -> String {
        switch error {
        case .nonFinite: return "nonFiniteValue"
        case .negativeSize: return "negativeSize"
        case .outOfRange: return "normalizedOutOfRange"
        case .invalidPixelDimension: return "invalidPixelDimension"
        case .emptyUnion: return "emptyUnion"
        case .emptyBlock: return "emptyBlock"
        }
    }

    private static func field(of error: OCRContractError) -> String {
        switch error {
        case .invalidPixelDimension(let field): return field
        case .nonFiniteValue(let field): return field
        case .negativeSize(let field): return field
        case .normalizedOutOfRange(let field): return field
        case .confidenceOutOfRange: return "confidence"
        case .invalidLanguageTag: return "detectedLanguages"
        case .duplicateLanguageTag: return "detectedLanguages"
        case .invalidText(let field): return field
        case .tooManyLanguages: return "detectedLanguages"
        }
    }

    private static func reason(of error: OCRContractError) -> String {
        switch error {
        case .invalidPixelDimension: return "invalidPixelDimension"
        case .nonFiniteValue: return "nonFiniteValue"
        case .negativeSize: return "negativeSize"
        case .normalizedOutOfRange: return "normalizedOutOfRange"
        case .confidenceOutOfRange: return "confidenceOutOfRange"
        case .invalidLanguageTag: return "invalidLanguageTag"
        case .duplicateLanguageTag: return "duplicateLanguageTag"
        case .invalidText: return "invalidText"
        case .tooManyLanguages: return "tooManyLanguages"
        }
    }
}

// swiftlint:enable force_try
