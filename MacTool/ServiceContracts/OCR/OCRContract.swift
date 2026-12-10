//
// OCRContract.swift
// MacTool 插件平台 · ServiceContracts 模块 · OCR（T29-01）
//
// OCR 服务契约冻结（docs/plugin-architecture.md 第 7 节、
// docs/plugin-sdk-protocol.md 第 5/11/12/13 节）：
// - 契约 ID `mactool.service.ocr`、版本 1.0.0、方法 `recognize`、
//   副作用 `pure`（识别为纯计算：不修改本地或远端状态，可取消、可重试）；
// - 图像输入以宿主资源句柄（ResourceID）引用，不在契约内传图像字节；
// - 坐标空间必须显式：`normalizedTopLeft` 为 [0, 1] 归一化、左上角
//   原点（x 向右、y 向下）；`pixelTopLeft` 为像素、左上角原点。两种
//   空间均不使用左下角原点，禁止 Provider 私自换算后不声明；
// - 图像方向使用 EXIF 取值 1...8（`OCRImageOrientation`），请求同时
//   给出像素宽高，横竖屏旋转不依赖隐式推断；
// - 空结果合法：`blocks: []` 表示识别到无文本，不以错误表达。
//
// swiftlint:disable force_try
// 理由：契约常量与 schema 数值均为已核对字面量，构造失败属编程错误。

import CoreTypes
import Foundation

/// OCR 契约校验错误：构造与解码共用，拒绝后不产生半合法 DTO。
public enum OCRContractError: Error, Equatable, Sendable {
    /// 像素尺寸非正数或超限（字段名为 DTO 属性名）。
    case invalidPixelDimension(field: String)
    /// 数值非有限（NaN / ±Infinity）。
    case nonFiniteValue(field: String)
    /// 矩形宽或高为负数。
    case negativeSize(field: String)
    /// 归一化坐标越界（x/y/右边缘/下边缘超出 [0, 1]）。
    case normalizedOutOfRange(field: String)
    /// 置信度不在 [0, 1]。
    case confidenceOutOfRange
    /// 语言标签非法（空、超长或字符不合 BCP 47 式标签规则）。
    case invalidLanguageTag(String)
    /// 语言列表含重复项。
    case duplicateLanguageTag(String)
    /// 文本为空或超长（行/块文本、语言列表项等）。
    case invalidText(field: String)
    /// 语言列表项数超限。
    case tooManyLanguages(limit: Int)
}

/// OCR 图像方向：EXIF 方向取值 1...8 的显式枚举。
/// 5...8 表示图像在显示时宽高互换（横竖屏旋转 90° 系）。
public enum OCRImageOrientation: Int, Sendable, Codable, Hashable, CaseIterable {
    case up = 1
    case upMirrored = 2
    case down = 3
    case downMirrored = 4
    case leftMirrored = 5
    case right = 6
    case rightMirrored = 7
    case left = 8

    /// 该方向是否交换宽高（值为 5...8 时显示尺寸宽高互换）。
    public var swapsDimensions: Bool { rawValue >= 5 }
}

/// OCR 坐标空间：坐标的单位与原点必须随响应显式声明，不允许猜测。
public enum OCRCoordinateSpace: String, Sendable, Codable, Hashable, CaseIterable {
    /// 归一化坐标：x/y/width/height 均在 [0, 1]，原点为图像左上角，
    /// x 向右、y 向下；右边缘 x+width 与下边缘 y+height 不得超过 1。
    case normalizedTopLeft
    /// 像素坐标：单位为像素，原点为图像左上角，x 向右、y 向下，
    /// x/y/width/height 均非负；像素上限不由本契约规定，由图像尺寸决定。
    case pixelTopLeft
}

/// OCR 识别模式。
public enum OCRRecognitionMode: String, Sendable, Codable, Hashable, CaseIterable {
    /// 高精度模式（优先文本完整性）。
    case accurate
    /// 快速模式（优先时延）。
    case fast
}

/// OCR 规范矩形：左上角 + 宽高。
/// 空间无关构造只校验有限数字与非负宽高；归一化范围校验须在
/// 已知坐标空间时通过 `validate(for:)` 或响应 DTO 构造完成。
public struct OCRBoundingBox: Sendable, Hashable, Codable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    /// 公开构造：数字必须有限，宽高非负，失败抛 `OCRContractError`。
    public init(x: Double, y: Double, width: Double, height: Double) throws {
        try Self.validateFinite(x: x, y: y, width: width, height: height)
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// 按坐标空间校验：归一化模式要求四值与右/下边缘均在 [0, 1]；
    /// 像素模式要求 x/y 非负（有限与非负宽高已由构造保证，复核以防
    /// 解码路径绕行）。
    public func validate(for space: OCRCoordinateSpace) throws {
        try Self.validateFinite(x: x, y: y, width: width, height: height)
        switch space {
        case .normalizedTopLeft:
            if x < 0 || x > 1 { throw OCRContractError.normalizedOutOfRange(field: "x") }
            if y < 0 || y > 1 { throw OCRContractError.normalizedOutOfRange(field: "y") }
            if width > 1 { throw OCRContractError.normalizedOutOfRange(field: "width") }
            if height > 1 { throw OCRContractError.normalizedOutOfRange(field: "height") }
            if x + width > 1 { throw OCRContractError.normalizedOutOfRange(field: "x+width") }
            if y + height > 1 { throw OCRContractError.normalizedOutOfRange(field: "y+height") }
        case .pixelTopLeft:
            if x < 0 { throw OCRContractError.negativeSize(field: "x") }
            if y < 0 { throw OCRContractError.negativeSize(field: "y") }
        }
    }

    static func validateFinite(x: Double, y: Double, width: Double, height: Double) throws {
        guard x.isFinite else { throw OCRContractError.nonFiniteValue(field: "x") }
        guard y.isFinite else { throw OCRContractError.nonFiniteValue(field: "y") }
        guard width.isFinite else { throw OCRContractError.nonFiniteValue(field: "width") }
        guard height.isFinite else { throw OCRContractError.nonFiniteValue(field: "height") }
        guard width >= 0 else { throw OCRContractError.negativeSize(field: "width") }
        guard height >= 0 else { throw OCRContractError.negativeSize(field: "height") }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let x = try container.decode(Double.self, forKey: .x)
        let y = try container.decode(Double.self, forKey: .y)
        let width = try container.decode(Double.self, forKey: .width)
        let height = try container.decode(Double.self, forKey: .height)
        do {
            try Self.validateFinite(x: x, y: y, width: width, height: height)
        } catch let error as OCRContractError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "OCRBoundingBox 被拒绝：\(error)"
            ))
        }
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(x, forKey: .x)
        try container.encode(y, forKey: .y)
        try container.encode(width, forKey: .width)
        try container.encode(height, forKey: .height)
    }

    enum CodingKeys: String, CodingKey {
        case x, y, width, height
    }
}

/// 置信度与语言标签的共用校验（文件内）。
enum OCRValueValidation {
    static func validateConfidence(_ confidence: Double?) throws {
        guard let confidence else { return }
        guard confidence.isFinite, confidence >= 0, confidence <= 1 else {
            throw OCRContractError.confidenceOutOfRange
        }
    }

    static func validateText(_ text: String, field: String, maxScalars: Int = 100_000) throws {
        guard !text.isEmpty, text.unicodeScalars.count <= maxScalars else {
            throw OCRContractError.invalidText(field: field)
        }
    }

    static func validateLanguageTags(_ tags: [String]) throws {
        guard tags.count <= OCRServiceContract.maxLanguages else {
            throw OCRContractError.tooManyLanguages(limit: OCRServiceContract.maxLanguages)
        }
        var seen = Set<String>()
        for tag in tags {
            guard isValidLanguageTag(tag) else {
                throw OCRContractError.invalidLanguageTag(tag)
            }
            guard seen.insert(tag).inserted else {
                throw OCRContractError.duplicateLanguageTag(tag)
            }
        }
    }

    /// BCP 47 式标签的受限形式：ASCII 字母/数字/连字符，总长 ≤ 35
    /// 码点，不以连字符开头或结尾，无连续连字符；下划线拒绝。
    static func isValidLanguageTag(_ tag: String) -> Bool {
        guard !tag.isEmpty, tag.unicodeScalars.count <= 35 else { return false }
        guard !tag.hasPrefix("-"), !tag.hasSuffix("-"), !tag.contains("--") else { return false }
        return tag.allSatisfy { character in
            guard let ascii = character.asciiValue else { return false }
            return (0x30...0x39).contains(ascii)
                || (0x41...0x5A).contains(ascii)
                || (0x61...0x7A).contains(ascii)
                || ascii == 0x2D
        }
    }
}

/// OCR 识别请求：图像以资源句柄引用，尺寸与方向显式给出。
public struct OCRRecognizeRequest: Sendable, Hashable, Codable {
    /// 图像资源句柄（宿主分配，不等于文件路径）。
    public let resourceID: ResourceID
    /// 图像像素宽（必须为正，最大 1_000_000）。
    public let pixelWidth: Int
    /// 图像像素高（必须为正，最大 1_000_000）。
    public let pixelHeight: Int
    /// EXIF 方向（1...8）；请求不做隐式旋转推断。
    public let orientation: OCRImageOrientation
    /// 期望坐标空间；响应坐标必须与本字段一致。
    public let coordinateSpace: OCRCoordinateSpace
    /// 期望语言标签列表（如 `zh-Hans`、`en`）；空数组表示自动检测。
    public let preferredLanguages: [String]
    /// 识别模式。
    public let recognitionMode: OCRRecognitionMode

    public init(
        resourceID: ResourceID,
        pixelWidth: Int,
        pixelHeight: Int,
        orientation: OCRImageOrientation,
        coordinateSpace: OCRCoordinateSpace,
        preferredLanguages: [String] = [],
        recognitionMode: OCRRecognitionMode = .accurate
    ) throws {
        try Self.validate(
            pixelWidth: pixelWidth, pixelHeight: pixelHeight,
            preferredLanguages: preferredLanguages
        )
        self.resourceID = resourceID
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.orientation = orientation
        self.coordinateSpace = coordinateSpace
        self.preferredLanguages = preferredLanguages
        self.recognitionMode = recognitionMode
    }

    static func validate(pixelWidth: Int, pixelHeight: Int, preferredLanguages: [String]) throws {
        guard pixelWidth > 0, pixelWidth <= OCRServiceContract.maxPixelDimension else {
            throw OCRContractError.invalidPixelDimension(field: "pixelWidth")
        }
        guard pixelHeight > 0, pixelHeight <= OCRServiceContract.maxPixelDimension else {
            throw OCRContractError.invalidPixelDimension(field: "pixelHeight")
        }
        try OCRValueValidation.validateLanguageTags(preferredLanguages)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let resourceID = try container.decode(ResourceID.self, forKey: .resourceID)
        let pixelWidth = try container.decode(Int.self, forKey: .pixelWidth)
        let pixelHeight = try container.decode(Int.self, forKey: .pixelHeight)
        let orientation = try container.decode(OCRImageOrientation.self, forKey: .orientation)
        let coordinateSpace = try container.decode(OCRCoordinateSpace.self, forKey: .coordinateSpace)
        let preferredLanguages = try container.decodeIfPresent(
            [String].self, forKey: .preferredLanguages) ?? []
        let recognitionMode = try container.decodeIfPresent(
            OCRRecognitionMode.self, forKey: .recognitionMode) ?? .accurate
        do {
            try Self.validate(
                pixelWidth: pixelWidth, pixelHeight: pixelHeight,
                preferredLanguages: preferredLanguages
            )
        } catch let error as OCRContractError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "OCRRecognizeRequest 被拒绝：\(error)"
            ))
        }
        self.resourceID = resourceID
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.orientation = orientation
        self.coordinateSpace = coordinateSpace
        self.preferredLanguages = preferredLanguages
        self.recognitionMode = recognitionMode
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(resourceID, forKey: .resourceID)
        try container.encode(pixelWidth, forKey: .pixelWidth)
        try container.encode(pixelHeight, forKey: .pixelHeight)
        try container.encode(orientation, forKey: .orientation)
        try container.encode(coordinateSpace, forKey: .coordinateSpace)
        try container.encode(preferredLanguages, forKey: .preferredLanguages)
        try container.encode(recognitionMode, forKey: .recognitionMode)
    }

    enum CodingKeys: String, CodingKey {
        case resourceID, pixelWidth, pixelHeight, orientation
        case coordinateSpace, preferredLanguages, recognitionMode
    }
}

/// OCR 识别行：文本、矩形与可选置信度。
public struct OCRTextLine: Sendable, Hashable, Codable {
    public let text: String
    public let boundingBox: OCRBoundingBox
    /// 置信度 [0, 1]；Provider 不提供时为 nil。
    public let confidence: Double?

    public init(text: String, boundingBox: OCRBoundingBox, confidence: Double? = nil) throws {
        try OCRValueValidation.validateText(text, field: "text")
        try OCRValueValidation.validateConfidence(confidence)
        self.text = text
        self.boundingBox = boundingBox
        self.confidence = confidence
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let text = try container.decode(String.self, forKey: .text)
        let boundingBox = try container.decode(OCRBoundingBox.self, forKey: .boundingBox)
        let confidence = try container.decodeIfPresent(Double.self, forKey: .confidence)
        do {
            try OCRValueValidation.validateText(text, field: "text")
            try OCRValueValidation.validateConfidence(confidence)
        } catch let error as OCRContractError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "OCRTextLine 被拒绝：\(error)"
            ))
        }
        self.text = text
        self.boundingBox = boundingBox
        self.confidence = confidence
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(text, forKey: .text)
        try container.encode(boundingBox, forKey: .boundingBox)
        try container.encodeIfPresent(confidence, forKey: .confidence)
    }

    enum CodingKeys: String, CodingKey {
        case text, boundingBox, confidence
    }
}

/// OCR 识别块：块文本、组成行、矩形与可选置信度/语言。
public struct OCRTextBlock: Sendable, Hashable, Codable {
    public let text: String
    public let lines: [OCRTextLine]
    public let boundingBox: OCRBoundingBox
    public let confidence: Double?
    /// 该块检测语言标签（单个）；未知时为 nil。
    public let detectedLanguage: String?

    public init(
        text: String,
        lines: [OCRTextLine],
        boundingBox: OCRBoundingBox,
        confidence: Double? = nil,
        detectedLanguage: String? = nil
    ) throws {
        try OCRValueValidation.validateText(text, field: "text")
        try OCRValueValidation.validateConfidence(confidence)
        if let detectedLanguage {
            try OCRValueValidation.validateLanguageTags([detectedLanguage])
        }
        self.text = text
        self.lines = lines
        self.boundingBox = boundingBox
        self.confidence = confidence
        self.detectedLanguage = detectedLanguage
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let text = try container.decode(String.self, forKey: .text)
        let lines = try container.decode([OCRTextLine].self, forKey: .lines)
        let boundingBox = try container.decode(OCRBoundingBox.self, forKey: .boundingBox)
        let confidence = try container.decodeIfPresent(Double.self, forKey: .confidence)
        let detectedLanguage = try container.decodeIfPresent(String.self, forKey: .detectedLanguage)
        do {
            try OCRValueValidation.validateText(text, field: "text")
            try OCRValueValidation.validateConfidence(confidence)
            if let detectedLanguage {
                try OCRValueValidation.validateLanguageTags([detectedLanguage])
            }
        } catch let error as OCRContractError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "OCRTextBlock 被拒绝：\(error)"
            ))
        }
        self.text = text
        self.lines = lines
        self.boundingBox = boundingBox
        self.confidence = confidence
        self.detectedLanguage = detectedLanguage
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(text, forKey: .text)
        try container.encode(lines, forKey: .lines)
        try container.encode(boundingBox, forKey: .boundingBox)
        try container.encodeIfPresent(confidence, forKey: .confidence)
        try container.encodeIfPresent(detectedLanguage, forKey: .detectedLanguage)
    }

    enum CodingKeys: String, CodingKey {
        case text, lines, boundingBox, confidence, detectedLanguage
    }
}

/// OCR 识别响应：块列表（可空）、坐标空间与检测语言。
/// 构造与解码均按 `coordinateSpace` 复核全部矩形（含行矩形）。
public struct OCRRecognizeResponse: Sendable, Hashable, Codable {
    public let blocks: [OCRTextBlock]
    public let coordinateSpace: OCRCoordinateSpace
    public let detectedLanguages: [String]

    /// 全部行文本按块/行顺序以换行连接（块文本不参与派生，避免重复）。
    public var plainText: String {
        blocks.flatMap(\.lines).map(\.text).joined(separator: "\n")
    }

    public init(
        blocks: [OCRTextBlock],
        coordinateSpace: OCRCoordinateSpace,
        detectedLanguages: [String] = []
    ) throws {
        try Self.validate(
            blocks: blocks, coordinateSpace: coordinateSpace,
            detectedLanguages: detectedLanguages
        )
        self.blocks = blocks
        self.coordinateSpace = coordinateSpace
        self.detectedLanguages = detectedLanguages
    }

    static func validate(
        blocks: [OCRTextBlock], coordinateSpace: OCRCoordinateSpace,
        detectedLanguages: [String]
    ) throws {
        try OCRValueValidation.validateLanguageTags(detectedLanguages)
        for block in blocks {
            try block.boundingBox.validate(for: coordinateSpace)
            for line in block.lines {
                try line.boundingBox.validate(for: coordinateSpace)
            }
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let blocks = try container.decode([OCRTextBlock].self, forKey: .blocks)
        let coordinateSpace = try container.decode(OCRCoordinateSpace.self, forKey: .coordinateSpace)
        let detectedLanguages = try container.decodeIfPresent(
            [String].self, forKey: .detectedLanguages) ?? []
        do {
            try Self.validate(
                blocks: blocks, coordinateSpace: coordinateSpace,
                detectedLanguages: detectedLanguages
            )
        } catch let error as OCRContractError {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "OCRRecognizeResponse 被拒绝：\(error)"
            ))
        }
        self.blocks = blocks
        self.coordinateSpace = coordinateSpace
        self.detectedLanguages = detectedLanguages
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(blocks, forKey: .blocks)
        try container.encode(coordinateSpace, forKey: .coordinateSpace)
        try container.encode(detectedLanguages, forKey: .detectedLanguages)
    }

    enum CodingKeys: String, CodingKey {
        case blocks, coordinateSpace, detectedLanguages
    }
}

/// OCR 契约冻结常量与 JSON Schema（T29-01）。
public enum OCRServiceContract {
    /// 冻结契约 ID。
    public static let contractID: ServiceContractID = try! ServiceContractID("mactool.service.ocr")
    /// 冻结契约版本 1.0.0。
    public static let contractVersion: SemanticVersion = try! SemanticVersion(parsing: "1.0.0")
    /// 冻结方法 ID。
    public static let methodID: MethodID = try! MethodID("recognize")
    /// 冻结副作用类别：识别为纯计算。
    public static let effect: EffectKind = .pure
    /// 像素尺寸上限。
    public static let maxPixelDimension = 1_000_000
    /// 语言列表项数上限。
    public static let maxLanguages = 16

    // MARK: Schema

    /// 请求 schema。归一化坐标范围不在本 schema 表达（同一 schema
    /// 服务两种坐标空间），由响应 DTO 解码按坐标空间强制校验。
    public static let requestSchema: JSONSchema = makeRequestSchema()
    /// 响应 schema；坐标 x/y 非负、宽高非负与置信度 [0, 1] 在 schema
    /// 层强制，归一化上界由 DTO 层强制（见上）。
    public static let responseSchema: JSONSchema = makeResponseSchema()

    private static func makeRequestSchema() -> JSONSchema {
        JSONSchema(
            types: [.object],
            properties: [
                "resourceID": JSONSchema(types: [.string], minLength: 1, maxLength: 256),
                "pixelWidth": integerSchema(minimum: 1, maximum: maxPixelDimension),
                "pixelHeight": integerSchema(minimum: 1, maximum: maxPixelDimension),
                "orientation": JSONSchema(
                    types: [.integer],
                    enum: (1...8).map { JSONValue.number(try! JSONNumber(Int64($0))) }
                ),
                "coordinateSpace": JSONSchema(
                    types: [.string],
                    enum: OCRCoordinateSpace.allCases.map { JSONValue.string($0.rawValue) }
                ),
                "preferredLanguages": JSONSchema(
                    types: [.array],
                    items: JSONSchema(types: [.string], minLength: 1, maxLength: 35),
                    maxItems: maxLanguages
                ),
                "recognitionMode": JSONSchema(
                    types: [.string],
                    enum: OCRRecognitionMode.allCases.map { JSONValue.string($0.rawValue) }
                )
            ],
            required: ["resourceID", "pixelWidth", "pixelHeight", "orientation", "coordinateSpace"],
            additionalProperties: false
        )
    }

    private static func makeResponseSchema() -> JSONSchema {
        JSONSchema(
            types: [.object],
            properties: [
                "blocks": JSONSchema(types: [.array], items: blockSchema()),
                "coordinateSpace": JSONSchema(
                    types: [.string],
                    enum: OCRCoordinateSpace.allCases.map { JSONValue.string($0.rawValue) }
                ),
                "detectedLanguages": JSONSchema(
                    types: [.array],
                    items: JSONSchema(types: [.string], minLength: 1, maxLength: 35),
                    maxItems: maxLanguages
                )
            ],
            required: ["blocks", "coordinateSpace"],
            additionalProperties: false
        )
    }

    private static func blockSchema() -> JSONSchema {
        JSONSchema(
            types: [.object],
            properties: [
                "text": JSONSchema(types: [.string], minLength: 1, maxLength: 100_000),
                "lines": JSONSchema(types: [.array], items: lineSchema()),
                "boundingBox": boundingBoxSchema(),
                "confidence": JSONSchema(
                    types: [.number], minimum: try! JSONNumber(0.0), maximum: try! JSONNumber(1.0)
                ),
                "detectedLanguage": JSONSchema(types: [.string], minLength: 1, maxLength: 35)
            ],
            required: ["text", "lines", "boundingBox"],
            additionalProperties: false
        )
    }

    private static func lineSchema() -> JSONSchema {
        JSONSchema(
            types: [.object],
            properties: [
                "text": JSONSchema(types: [.string], minLength: 1, maxLength: 100_000),
                "boundingBox": boundingBoxSchema(),
                "confidence": JSONSchema(
                    types: [.number], minimum: try! JSONNumber(0.0), maximum: try! JSONNumber(1.0)
                )
            ],
            required: ["text", "boundingBox"],
            additionalProperties: false
        )
    }

    private static func boundingBoxSchema() -> JSONSchema {
        JSONSchema(
            types: [.object],
            properties: [
                "x": JSONSchema(types: [.number], minimum: try! JSONNumber(0.0)),
                "y": JSONSchema(types: [.number], minimum: try! JSONNumber(0.0)),
                "width": JSONSchema(types: [.number], minimum: try! JSONNumber(0.0)),
                "height": JSONSchema(types: [.number], minimum: try! JSONNumber(0.0))
            ],
            required: ["x", "y", "width", "height"],
            additionalProperties: false
        )
    }

    private static func integerSchema(minimum: Int, maximum: Int) -> JSONSchema {
        JSONSchema(
            types: [.integer],
            minimum: try! JSONNumber(Int64(minimum)),
            maximum: try! JSONNumber(Int64(maximum))
        )
    }
}

// swiftlint:enable force_try
