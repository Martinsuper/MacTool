//
// OCRCoordinateConversion.swift
// MacTool 插件平台 · PlatformServices 模块 · Providers/OCR
//
// OCR 原始观测与坐标换算核心（T51；docs/plugin-implementation-tasks.md
// T51、ServiceContracts OCR 契约 T29-01）：
// - 后端原始观测以 Vision 口径给出：归一化坐标、左下角原点、y 轴向上，
//   且作用于已定向（按 EXIF 方向展示）图像；
// - 按请求坐标空间换算为契约口径：`normalizedTopLeft` 为归一化左上角
//   原点（y' = 1 − (y + h)，宽高不变）；`pixelTopLeft` 为像素左上角
//   原点（按定向后宽高缩放，方向 5–8 时宽高互换）；
// - 越界、非有限、负宽高的原始观测结构化拒绝，换算不产出部分结果；
//   校验字段口径与 OCRContract 的 DTO 校验一致（x/y/width/height 及
//   x+width、y+height 边缘），不另造分叉。
//
// 模块边界：本文件只允许 import PluginSDK 与 Foundation；PluginSDK
// 已传递导出 CoreTypes 与 ServiceContracts。不导入 PluginKernel /
// ExtensionTransport，Provider 注册装配由宿主层后续桥接。
//

import Foundation
import PluginSDK

/// 后端原始文本观测（行级）：矩形为 Vision 口径（归一化、左下角原点、
/// y 向上，作用于已定向图像），文本与置信度原样透传。
///
/// 本类型的公开构造故意不做校验：越界/非有限/负宽高的观测必须先能
/// 被构造出来，再由换算核心结构化拒绝（拒绝即不产出部分结果）。
public struct OCRBackendObservation: Sendable, Hashable {
    /// 行文本（候选字符串原文）。
    public let text: String
    /// 左边界（归一化，Vision 口径，原点在左下角）。
    public let x: Double
    /// 下边界（归一化，Vision 口径，y 轴向上）。
    public let y: Double
    /// 宽度（归一化）。
    public let width: Double
    /// 高度（归一化）。
    public let height: Double
    /// 置信度；后端不提供时为 nil。
    public let confidence: Double?

    /// 公开构造：不校验数值，后端缝隙与测试夹具均可构造任意原始值，
    /// 合法性由坐标换算与契约 DTO 复核裁决。
    public init(
        text: String,
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        confidence: Double? = nil
    ) {
        self.text = text
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.confidence = confidence
    }
}

/// 后端原始文本块：至少含一行观测；块矩形为其行矩形的并集，
/// 块文本为各行文本按顺序以换行连接（与响应 `plainText` 派生一致）。
public struct OCRBackendTextBlock: Sendable, Hashable {
    /// 组成块的行观测（按后端返回顺序）。
    public let observations: [OCRBackendObservation]

    /// 公开构造：不校验行数（空块由 Provider 映射阶段结构化拒绝）。
    public init(observations: [OCRBackendObservation]) {
        self.observations = observations
    }
}

/// 坐标换算拒绝原因：字段名口径与 OCRContract 校验一致。
public enum OCRCoordinateConversionError: Error, Equatable, Sendable {
    /// 数值非有限（NaN / ±Infinity），字段名为原始观测属性名。
    case nonFinite(field: String)
    /// 矩形宽或高为负数。
    case negativeSize(field: String)
    /// 归一化坐标越界（x/y/width/height 或右/上边缘超出 [0, 1]）。
    case outOfRange(field: String)
    /// 定向后像素尺寸非正数，字段名为像素尺寸名。
    case invalidPixelDimension(field: String)
    /// 并集输入为空（无行可并）。
    case emptyUnion
    /// 后端块无行观测（空块不可映射为契约块）。
    case emptyBlock
}

/// 坐标换算纯函数集合：无状态、无副作用，可独立穷举测试。
public enum OCRCoordinateConverter {
    /// 定向后像素尺寸：方向 5–8（`swapsDimensions`）时宽高互换，
    /// 其余方向保持请求给出的存储尺寸。
    public static func orientedPixelSize(
        pixelWidth: Int,
        pixelHeight: Int,
        orientation: OCRImageOrientation
    ) throws -> (width: Int, height: Int) {
        guard pixelWidth > 0 else {
            throw OCRCoordinateConversionError.invalidPixelDimension(field: "pixelWidth")
        }
        guard pixelHeight > 0 else {
            throw OCRCoordinateConversionError.invalidPixelDimension(field: "pixelHeight")
        }
        if orientation.swapsDimensions {
            return (width: pixelHeight, height: pixelWidth)
        }
        return (width: pixelWidth, height: pixelHeight)
    }

    /// 将一条原始观测换算为请求坐标空间下的契约矩形。
    ///
    /// 原始观测先按 Vision 归一化口径全量校验（有限、非负宽高、
    /// 四值与右/上边缘均在 [0, 1]）；任一失败即抛错，不产出
    /// 部分换算结果。`normalizedTopLeft` 时 y' = 1 − (y + h)，
    /// 宽高不变；`pixelTopLeft` 时再按定向后宽高缩放。
    public static func convert(
        _ observation: OCRBackendObservation,
        to space: OCRCoordinateSpace,
        orientedPixelWidth: Int,
        orientedPixelHeight: Int
    ) throws -> OCRBoundingBox {
        try validate(observation)
        guard orientedPixelWidth > 0 else {
            throw OCRCoordinateConversionError.invalidPixelDimension(
                field: "orientedPixelWidth")
        }
        guard orientedPixelHeight > 0 else {
            throw OCRCoordinateConversionError.invalidPixelDimension(
                field: "orientedPixelHeight")
        }
        let topLeftY = 1 - (observation.y + observation.height)
        switch space {
        case .normalizedTopLeft:
            return try OCRBoundingBox(
                x: observation.x,
                y: topLeftY,
                width: observation.width,
                height: observation.height
            )
        case .pixelTopLeft:
            return try OCRBoundingBox(
                x: observation.x * Double(orientedPixelWidth),
                y: topLeftY * Double(orientedPixelHeight),
                width: observation.width * Double(orientedPixelWidth),
                height: observation.height * Double(orientedPixelHeight)
            )
        }
    }

    /// 按请求整体换算：定向尺寸与坐标空间均取自请求，不隐式推断方向。
    public static func convert(
        _ observation: OCRBackendObservation,
        request: OCRRecognizeRequest
    ) throws -> OCRBoundingBox {
        let oriented = try orientedPixelSize(
            pixelWidth: request.pixelWidth,
            pixelHeight: request.pixelHeight,
            orientation: request.orientation
        )
        return try convert(
            observation,
            to: request.coordinateSpace,
            orientedPixelWidth: oriented.width,
            orientedPixelHeight: oriented.height
        )
    }

    /// 矩形集合的并集：左上角取各矩形最小 x/y，右/下边缘取最大
    /// x+width、y+height。空集合结构化拒绝（`emptyUnion`）。
    public static func union(of boxes: [OCRBoundingBox]) throws -> OCRBoundingBox {
        guard let first = boxes.first else {
            throw OCRCoordinateConversionError.emptyUnion
        }
        var minX = first.x
        var minY = first.y
        var maxX = first.x + first.width
        var maxY = first.y + first.height
        for box in boxes.dropFirst() {
            minX = min(minX, box.x)
            minY = min(minY, box.y)
            maxX = max(maxX, box.x + box.width)
            maxY = max(maxY, box.y + box.height)
        }
        return try OCRBoundingBox(
            x: minX,
            y: minY,
            width: maxX - minX,
            height: maxY - minY
        )
    }

    /// 原始观测全量校验：有限数字、非负宽高、归一化四值与右/上
    /// 边缘均在 [0, 1]。字段顺序与 OCRContract DTO 校验一致。
    static func validate(_ observation: OCRBackendObservation) throws {
        guard observation.x.isFinite else {
            throw OCRCoordinateConversionError.nonFinite(field: "x")
        }
        guard observation.y.isFinite else {
            throw OCRCoordinateConversionError.nonFinite(field: "y")
        }
        guard observation.width.isFinite else {
            throw OCRCoordinateConversionError.nonFinite(field: "width")
        }
        guard observation.height.isFinite else {
            throw OCRCoordinateConversionError.nonFinite(field: "height")
        }
        guard observation.width >= 0 else {
            throw OCRCoordinateConversionError.negativeSize(field: "width")
        }
        guard observation.height >= 0 else {
            throw OCRCoordinateConversionError.negativeSize(field: "height")
        }
        guard observation.x >= 0, observation.x <= 1 else {
            throw OCRCoordinateConversionError.outOfRange(field: "x")
        }
        guard observation.y >= 0, observation.y <= 1 else {
            throw OCRCoordinateConversionError.outOfRange(field: "y")
        }
        guard observation.width <= 1 else {
            throw OCRCoordinateConversionError.outOfRange(field: "width")
        }
        guard observation.height <= 1 else {
            throw OCRCoordinateConversionError.outOfRange(field: "height")
        }
        guard observation.x + observation.width <= 1 else {
            throw OCRCoordinateConversionError.outOfRange(field: "x+width")
        }
        guard observation.y + observation.height <= 1 else {
            throw OCRCoordinateConversionError.outOfRange(field: "y+height")
        }
    }
}
