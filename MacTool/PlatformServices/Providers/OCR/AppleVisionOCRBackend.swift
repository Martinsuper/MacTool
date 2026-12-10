//
// AppleVisionOCRBackend.swift
// MacTool 插件平台 · PlatformServices 模块 · Providers/OCR
//
// Apple Vision OCR 后端适配（T51 编译面）：
// - 以 Vision 框架 `VNRecognizeTextRequest` 在经 ImageIO 解码的
//   CGImage 上识别；请求语言与准确度模式映射到框架选项，结果以
//   Vision 原始观测（归一化、左下角原点、作用于已定向图像）回传
//   后端缝隙，由 Provider 层换算为契约口径；
// - 图像字节经注入的 `ImageDataProvider` 按资源句柄取得（宿主资源
//   存储桥接由组装侧后续提供）；框架不可用 / 数据不可用 / 解码失败
//   一律结构化 `dependencyUnavailable`，不回显后端原始描述；
// - Vision 不提供段落层级：每条文本观测映射为单行块（行取候选文本
//   与置信度、行矩形取观测 bounds），观测无候选时确定性跳过。
//
// 模块边界：本文件为系统的适配文件，允许额外导入 Vision 与
// ImageIO；禁止 AppKit / SwiftUI，不导入 PluginKernel /
// ExtensionTransport。本波次不调用真实识别（测试使用假后端）。
//

import Foundation
import ImageIO
import PluginSDK
import Vision

/// Apple Vision OCR 后端：实现 `OCRRecognitionBackend` 缝隙。
public struct AppleVisionOCRBackend: OCRRecognitionBackend {
    /// 按资源句柄取得图像字节：由宿主组装侧桥接到资源存储，
    /// 失败（缺失/过期/解码前置错误）由本适配层归一为
    /// `dependencyUnavailable`。
    public typealias ImageDataProvider = @Sendable (ResourceID) async throws -> Data

    private let imageDataProvider: ImageDataProvider

    /// 公开构造：注入图像数据提供者。
    public init(imageDataProvider: @escaping ImageDataProvider) {
        self.imageDataProvider = imageDataProvider
    }

    /// 执行 Vision 文本识别并回传原始观测块。
    public func recognize(
        _ request: OCRBackendRequest
    ) async throws -> [OCRBackendTextBlock] {
        let data: Data
        do {
            data = try await imageDataProvider(request.resourceID)
        } catch let error as PluginError {
            // 宿主桥接已结构化的错误（如租约过期）原样透传。
            throw error
        } catch {
            throw PluginError.dependencyUnavailable("OCR 图像数据不可用")
        }
        guard !data.isEmpty,
            let source = CGImageSourceCreateWithData(data as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            throw PluginError.dependencyUnavailable("OCR 图像解码失败")
        }

        let visionRequest = VNRecognizeTextRequest()
        visionRequest.recognitionLevel = request.recognitionMode == .accurate
            ? .accurate
            : .fast
        if !request.preferredLanguages.isEmpty {
            visionRequest.recognitionLanguages = request.preferredLanguages
        }
        // 以 EXIF 方向告知框架图像朝向，使观测 bounds 作用于
        // 已定向图像，与坐标换算核心的口径前提一致。
        let handler = VNImageRequestHandler(
            cgImage: image,
            orientation: Self.cgOrientation(request.orientation),
            options: [:]
        )
        do {
            try handler.perform([visionRequest])
        } catch {
            throw PluginError.dependencyUnavailable("OCR 识别框架不可用")
        }

        var blocks: [OCRBackendTextBlock] = []
        for result in visionRequest.results ?? [] {
            guard let candidate = result.topCandidates(1).first else {
                continue
            }
            let bounds = result.boundingBox
            blocks.append(OCRBackendTextBlock(observations: [
                OCRBackendObservation(
                    text: candidate.string,
                    x: Double(bounds.origin.x),
                    y: Double(bounds.origin.y),
                    width: Double(bounds.size.width),
                    height: Double(bounds.size.height),
                    confidence: Double(candidate.confidence)
                )
            ]))
        }
        return blocks
    }

    /// EXIF 方向 → CGImagePropertyOrientation（显式映射，不依赖数值巧合）。
    static func cgOrientation(
        _ orientation: OCRImageOrientation
    ) -> CGImagePropertyOrientation {
        switch orientation {
        case .up: return .up
        case .upMirrored: return .upMirrored
        case .down: return .down
        case .downMirrored: return .downMirrored
        case .leftMirrored: return .leftMirrored
        case .right: return .right
        case .rightMirrored: return .rightMirrored
        case .left: return .left
        }
    }
}
