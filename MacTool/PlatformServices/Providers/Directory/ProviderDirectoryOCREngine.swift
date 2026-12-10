//
// ProviderDirectoryOCREngine.swift
// MacTool 插件平台 · PlatformServices 模块 · Providers/Directory（T55）
//
// OCR 族远程引擎（T55-01..T55-07）：共用骨架发送，三族映射分离：
// - 请求映射按 `requestMappingID` 分派（各家最小形态冻结于定义
//   文件注释）：七家正文均携带资源句柄原文、像素尺寸与方向，差异
//   只在键名与嵌套；本合同只有资源句柄无字节面，字节物化为宿主
//   资源缝隙职责，不在本波次。正文以 JSONValue 编码后发送；
// - 响应映射按 `responseMappingID` 分派到统一最小行形态解析：
//   线坐标为归一化左上原点 `x/y/width/height`；适配器先翻转为
//   T51 Vision 口径观测（底边 y = 1 − (y + h)），再复用
//   `OCRCoordinateConverter.convert`（方向/坐标空间）与
//   `.union`（块并集）共享纯函数面，最后经契约 DTO 全量复检
//   （置信度、语言标签、归一化上界）；块文本按行连接，块置信度
//   取最小行置信度（任一行缺失则块为空），与 T51 组装口径一致；
// - 错误分类冻结（与 T51 口径一致）：畸形响应与契约不合规结果为
//   `businessFailure/never`（details 只含字段名与原因码）；HTTP
//   5xx 为 `businessFailure/safe`（纯计算可新建操作重试）附状态
//   码细节；4xx 与其余状态为 `businessFailure/never`；传输含糊
//   失败（连接丢失/提供者超时/派发前确定失败）归一为
//   `businessFailure/safe`，传输期限为 `deadlineExceeded`，取消
//   （含派发后取消）为 `cancelled`；结构化 `PluginError`（策略/
//   凭据拒绝）原样上抛，错误文本不回显正文、头值与后端原文；
// - 取消：入口检查在触达传输前生效（零发送）；传输中取消单次
//   调用即停——引擎任何路径传输至多调用一次，绝不重试。
//
// 模块边界：本文件只允许 import PluginSDK 与 Foundation。
//

import Foundation
import PluginSDK

/// OCR 扩展提供方：绑定目录定义 + 远程配置 + 引擎，经契约
/// `invoke(_:context:)` 暴露（与 T51 本地提供方同一方法面）。
public struct ProviderDirectoryOCRProvider: ServiceProvider {
    public typealias Input = OCRRecognizeRequest
    public typealias Output = OCRRecognizeResponse

    /// 本提供方定义（族必须为 OCR，构造时校验）。
    public let definition: ProviderDirectoryDefinition
    /// 远程配置（端点覆盖与凭据绑定）。
    public let configuration: ProviderDirectoryRemoteConfiguration
    private let executor: ProviderDirectoryRemoteExecutor

    public init(
        definition: ProviderDirectoryDefinition,
        configuration: ProviderDirectoryRemoteConfiguration,
        executor: ProviderDirectoryRemoteExecutor
    ) throws {
        guard definition.family == .ocr else {
            throw PluginError.invalidState("OCR 提供方定义族不符")
        }
        self.definition = definition
        self.configuration = configuration
        self.executor = executor
    }

    /// 由目录按 ProviderID 构造；缺失定义以结构化错误拒绝（不假成功）。
    public init(
        providerID: ProviderID,
        directory: ProviderDirectory,
        configuration: ProviderDirectoryRemoteConfiguration,
        executor: ProviderDirectoryRemoteExecutor
    ) throws {
        guard let definition = directory.definition(providerID: providerID) else {
            throw PluginError.invalidState("OCR 提供方不在扩展目录中")
        }
        try self.init(definition: definition, configuration: configuration, executor: executor)
    }

    public func invoke(
        _ input: OCRRecognizeRequest,
        context: any OperationContext
    ) async throws -> OCRRecognizeResponse {
        try context.checkCancellation()
        let operationID = context.identity.operationID

        // 请求映射（按定义策略标识分派；未知标识结构化拒绝）。
        let bodyObject = try Self.requestBody(definition: definition, request: input)
        let body = try JSONEncoder().encode(bodyObject)
        let urlString = executor.resolvedURLString(
            definition: definition, configuration: configuration)
        let headers = [ProviderDirectoryHTTPHeaderField(name: "Content-Type", value: "application/json")]

        // 发送恰一次；传输失败按 T51 口径分类。
        let response: ProviderDirectoryHTTPResponse
        do {
            response = try await executor.sendOnce(
                definition: definition, configuration: configuration,
                urlString: urlString, headers: headers, body: body)
        } catch let error as PluginError {
            throw error
        } catch is CancellationError {
            throw PluginError.cancelled("OCR 识别已取消", operationID: operationID)
        } catch let failure as ProviderDirectoryTransportFailure {
            throw Self.transportError(failure, operationID: operationID)
        }
        try context.checkCancellation()

        // 状态码分类（5xx 纯计算可安全新建操作；4xx 不重试）。
        switch response.statusCode {
        case 200...299:
            break
        case 500...599:
            throw PluginError.businessFailure(
                "OCR 服务暂时不可用（状态码 \(response.statusCode)）",
                retry: .safe, operationID: operationID,
                details: Self.statusDetails(response.statusCode, token: "http_server_error"))
        case 400...499:
            throw PluginError.businessFailure(
                "OCR 请求被远端明确拒绝（状态码 \(response.statusCode)）",
                retry: .never, operationID: operationID,
                details: Self.statusDetails(response.statusCode, token: "http_client_error"))
        default:
            throw PluginError.businessFailure(
                "OCR 收到未预期状态码（\(response.statusCode)）",
                retry: .never, operationID: operationID,
                details: Self.statusDetails(response.statusCode, token: "http_unexpected_status"))
        }

        return try Self.mapResponse(
            definition: definition, request: input, body: response.body, operationID: operationID)
    }

    // MARK: - 请求映射

    /// 请求体映射：公共字段 `imageRef`（资源句柄原文）、`imageSize`、
    /// `orientation` 全族携带；各家键名/嵌套按其公开惯例最小形态：
    /// 百度 `image/language_type`、腾讯 `image/action`、Google
    /// `requests[].image.contentRef + features[TEXT_DETECTION]`、
    /// Azure `url/language`、OCR.space `base64Image/OCREngine`、
    /// OpenAI 兼容与 Ollama `messages` 嵌套。语言取首选列表首项，
    /// 空列表按各家缺省（auto/unk/eng）。
    static func requestBody(definition: ProviderDirectoryDefinition, request: OCRRecognizeRequest) throws -> JSONValue {
        let imageRef = request.resourceID.rawValue
        let firstLanguage = request.preferredLanguages.first
        let size: JSONValue = .object([
            "width": .number(try JSONNumber(Int64(request.pixelWidth))),
            "height": .number(try JSONNumber(Int64(request.pixelHeight)))
        ])
        func common(extra: [String: JSONValue]) throws -> JSONValue {
            var fields = extra
            fields["imageRef"] = .string(imageRef)
            fields["imageSize"] = size
            fields["orientation"] = .number(try JSONNumber(Int64(request.orientation.rawValue)))
            fields["coordinateSpace"] = .string(request.coordinateSpace.rawValue)
            fields["preferredLanguages"] = .array(request.preferredLanguages.map(JSONValue.string))
            return .object(fields)
        }
        switch definition.requestMappingID {
        case "ocr.baidu.request.v1":
            return try common(extra: [
                "image": .string(imageRef),
                "language_type": .string(firstLanguage ?? "auto"),
                "detect_direction": .bool(true)
            ])
        case "ocr.tencent.request.v1":
            return try common(extra: [
                "image": .string(imageRef),
                "action": .string("GeneralBasicOCR"),
                "languageType": .string(firstLanguage ?? "auto")
            ])
        case "ocr.googleVision.request.v1":
            return try common(extra: [
                "requests": .array([.object([
                    "image": .object(["contentRef": .string(imageRef)]),
                    "features": .array([.object([
                        "type": .string("TEXT_DETECTION"),
                        "maxResults": .number(.int(1))
                    ])]),
                    "imageContext": .object([
                        "languageHints": .array(request.preferredLanguages.map(JSONValue.string))
                    ])
                ])])
            ])
        case "ocr.azureVision.request.v1":
            return try common(extra: [
                "url": .string(imageRef),
                "language": .string(firstLanguage ?? "unk"),
                "detectOrientation": .bool(true),
                "model": .string("read")
            ])
        case "ocr.ocrspace.request.v1":
            return try common(extra: [
                "base64Image": .string(imageRef),
                "isOverlayRequired": .bool(false),
                "scale": .bool(true),
                "OCREngine": .string("2"),
                "language": .string(firstLanguage ?? "eng")
            ])
        case "ocr.openaiCompatible.request.v1":
            return try common(extra: [
                "model": .string("vision-ocr"),
                "messages": .array([.object([
                    "role": .string("user"),
                    "content": .array([
                        .object(["type": .string("text"), "text": .string("OCR")]),
                        .object([
                            "type": .string("image_url"),
                            "image_url": .object(["url": .string(imageRef)])
                        ])
                    ])
                ])])
            ])
        case "ocr.ollama.request.v1":
            return try common(extra: [
                "model": .string("llava"),
                "messages": .array([.object([
                    "role": .string("user"),
                    "content": .string("OCR"),
                    "images": .array([.string(imageRef)])
                ])]),
                "stream": .bool(false)
            ])
        default:
            throw PluginError.invalidState("OCR 请求映射未实现")
        }
    }

    // MARK: - 响应映射

    /// 响应映射：最小行形态归一化左上坐标 → 翻转至 T51 观测口径 →
    /// 共享换算（convert/union）→ 契约 DTO 复检。空行数组合法返回
    /// 空块；畸形/越界/不合契约结构化拒绝，不产出部分结果。
    static func mapResponse(
        definition: ProviderDirectoryDefinition,
        request: OCRRecognizeRequest,
        body: Data,
        operationID: OperationID?
    ) throws -> OCRRecognizeResponse {
        let root: JSONValue
        do {
            root = try StrictJSON.parse(body)
        } catch {
            throw malformed(field: "response", operationID: operationID)
        }
        guard case .object = root else {
            throw malformed(field: "response", operationID: operationID)
        }
        guard let linesValue = root[definition.responseLinesKey],
            case .array(let lineValues) = linesValue
        else {
            throw malformed(field: definition.responseLinesKey, operationID: operationID)
        }

        var observations: [OCRBackendObservation] = []
        observations.reserveCapacity(lineValues.count)
        for lineValue in lineValues {
            guard case .object = lineValue,
                let text = ocrString(lineValue[definition.responseTextKey]),
                let x = ocrNumber(lineValue["x"]),
                let y = ocrNumber(lineValue["y"]),
                let width = ocrNumber(lineValue["width"]),
                let height = ocrNumber(lineValue["height"])
            else {
                throw malformed(field: "lines", operationID: operationID)
            }
            // 归一化左上 → Vision 左下观测口径（仅 y 翻转，宽高不变），
            // 随后由 T51 换算面按请求坐标空间/方向统一产出契约矩形。
            observations.append(OCRBackendObservation(
                text: text,
                x: x,
                y: 1 - (y + height),
                width: width,
                height: height,
                confidence: lineValue["confidence"].flatMap(ocrNumber)
            ))
        }

        let detectedLanguages = ocrStringArray(root["detectedLanguages"])
        do {
            if observations.isEmpty {
                // 空结果合法（T51 口径）：空块响应，坐标空间与请求一致。
                return try OCRRecognizeResponse(
                    blocks: [], coordinateSpace: request.coordinateSpace,
                    detectedLanguages: detectedLanguages)
            }
            var lines: [OCRTextLine] = []
            lines.reserveCapacity(observations.count)
            for observation in observations {
                lines.append(try OCRTextLine(
                    text: observation.text,
                    boundingBox: try OCRCoordinateConverter.convert(
                        observation, request: request),
                    confidence: observation.confidence))
            }
            let blockBox = try OCRCoordinateConverter.union(of: lines.map(\.boundingBox))
            let blockConfidence: Double? = lines.contains(where: { $0.confidence == nil })
                ? nil
                : lines.compactMap(\.confidence).min()
            let block = try OCRTextBlock(
                text: lines.map(\.text).joined(separator: "\n"),
                lines: lines,
                boundingBox: blockBox,
                confidence: blockConfidence,
                detectedLanguage: detectedLanguages.first)
            return try OCRRecognizeResponse(
                blocks: [block],
                coordinateSpace: request.coordinateSpace,
                detectedLanguages: detectedLanguages)
        } catch let error as OCRCoordinateConversionError {
            throw invalidResult(
                field: ocrField(of: error), reason: ocrReason(of: error),
                operationID: operationID)
        } catch let error as OCRContractError {
            throw invalidResult(
                field: ocrField(of: error), reason: ocrReason(of: error),
                operationID: operationID)
        }
    }

    // MARK: - 错误分类（冻结，均不含正文/头值/后端原文）

    /// 传输失败 → PluginError（T51 口径，不经 Translation 五表）。
    static func transportError(
        _ failure: ProviderDirectoryTransportFailure, operationID: OperationID?
    ) -> PluginError {
        switch failure {
        case .deadlineExceeded:
            return PluginError.deadlineExceeded(
                "OCR 识别超过操作期限", operationID: operationID)
        case .cancelledAfterDispatch:
            return PluginError.cancelled("OCR 识别已取消", operationID: operationID)
        case .connectionLost, .providerTimeout, .definiteFailure:
            return PluginError.businessFailure(
                "OCR 识别失败", retry: .safe, operationID: operationID)
        }
    }

    static func statusDetails(_ statusCode: Int, token: String) -> JSONValue {
        .object([
            "error": .string(token),
            "statusCode": .number(.int(Int64(statusCode)))
        ])
    }

    static func malformed(field: String, operationID: OperationID?) -> PluginError {
        PluginError.businessFailure(
            "OCR 结果不符合契约", retry: .never, operationID: operationID,
            details: .object([
                "error": .string("malformedResponse"),
                "field": .string(field)
            ]))
    }

    static func invalidResult(
        field: String, reason: String, operationID: OperationID?
    ) -> PluginError {
        PluginError.businessFailure(
            "OCR 结果不符合契约", retry: .never, operationID: operationID,
            details: .object([
                "error": .string("invalidResponse"),
                "field": .string(field),
                "reason": .string(reason)
            ]))
    }

    private static func ocrField(of error: OCRCoordinateConversionError) -> String {
        switch error {
        case .nonFinite(let field): return field
        case .negativeSize(let field): return field
        case .outOfRange(let field): return field
        case .invalidPixelDimension(let field): return field
        case .emptyUnion, .emptyBlock: return "blocks"
        }
    }

    private static func ocrReason(of error: OCRCoordinateConversionError) -> String {
        switch error {
        case .nonFinite: return "nonFiniteValue"
        case .negativeSize: return "negativeSize"
        case .outOfRange: return "normalizedOutOfRange"
        case .invalidPixelDimension: return "invalidPixelDimension"
        case .emptyUnion: return "emptyUnion"
        case .emptyBlock: return "emptyBlock"
        }
    }

    private static func ocrField(of error: OCRContractError) -> String {
        switch error {
        case .invalidPixelDimension(let field): return field
        case .nonFiniteValue(let field): return field
        case .negativeSize(let field): return field
        case .normalizedOutOfRange(let field): return field
        case .confidenceOutOfRange: return "confidence"
        case .invalidLanguageTag, .duplicateLanguageTag, .tooManyLanguages:
            return "detectedLanguages"
        case .invalidText(let field): return field
        }
    }

    private static func ocrReason(of error: OCRContractError) -> String {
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

// MARK: - 最小形态读取辅助（文件内）

private func ocrString(_ value: JSONValue?) -> String? {
    guard let value, case .string(let text) = value else { return nil }
    return text
}

private func ocrNumber(_ value: JSONValue?) -> Double? {
    guard let value, case .number(let number) = value else { return nil }
    return number.doubleValue
}

private func ocrStringArray(_ value: JSONValue?) -> [String] {
    guard let value, case .array(let elements) = value else { return [] }
    return elements.compactMap(ocrString)
}
