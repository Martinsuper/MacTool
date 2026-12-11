//
// ScreenshotEditorSeams.swift
// MacTool 插件平台 · FeaturePlugins 模块 · ScreenshotEditor
//
// 截图编辑注入缝隙（T49-03 / T49-04，docs/plugin-implementation-tasks.md T49）：
// - 导入源：异步取入帧字节（或仅帧描述），须协作响应任务取消，
//   并以累计字节口径回调进度（协调器按节流环转发与计数）；
// - 缩略图生成：由源帧描述生成预览尺寸与字节数（不回传像素正文）；
// - 编解码：以归一化区域与元素清单的纯值描述为输入编码目标格式，
//   内核不做像素运算；真实像素编解码器由 App 接线层实现；
// - 本文件仅导入 Foundation 与 PluginSDK。
//

import Foundation
import PluginSDK

// MARK: - 后台导入

/// 后台导入请求：不透明源标识 + 可选预计字节数（额度预检口径）。
public struct ScreenshotEditorImportRequest: Sendable, Hashable {
    /// 源标识（不透明，如 T48 会话标识、资源标识或导入句柄；非空且 ≤ 256 字节）。
    public let sourceIdentifier: String
    /// 预计字节数（出现时须 ≥ 1；协调器据此在触达导入源前做额度预检）。
    public let expectedByteCount: Int64?

    /// 公开构造：源标识非空且 ≤ 256 字节、预计字节数（出现时）≥ 1，
    /// 否则抛 `PluginError`（invalidState）。
    public init(sourceIdentifier: String, expectedByteCount: Int64? = nil) throws {
        guard !sourceIdentifier.isEmpty else {
            throw PluginError.invalidState("导入源标识不能为空")
        }
        guard sourceIdentifier.utf8.count <= 256 else {
            throw PluginError.invalidState("导入源标识超过 256 字节")
        }
        if let expectedByteCount, expectedByteCount < 1 {
            throw PluginError.invalidState("导入预计字节数必须 ≥ 1")
        }
        self.sourceIdentifier = sourceIdentifier
        self.expectedByteCount = expectedByteCount
    }
}

/// 导入进度：累计已接收字节（单调不减口径）与可选总字节数。
public struct ScreenshotEditorImportProgress: Sendable, Hashable {
    /// 累计已接收字节数（非负）。
    public let bytesReceived: Int64
    /// 总字节数（出现时须 ≥ 1 且不小于累计已接收字节）。
    public let totalBytes: Int64?

    /// 公开构造：累计字节非负；总字节（出现时）≥ 1 且 ≥ 累计字节，
    /// 否则抛 `PluginError`（invalidState）。
    public init(bytesReceived: Int64, totalBytes: Int64? = nil) throws {
        guard bytesReceived >= 0 else {
            throw PluginError.invalidState("导入进度累计字节不能为负数")
        }
        if let totalBytes {
            guard totalBytes >= 1 else {
                throw PluginError.invalidState("导入进度总字节必须 ≥ 1")
            }
            guard bytesReceived <= totalBytes else {
                throw PluginError.invalidState("导入进度累计字节不能超过总字节")
            }
        }
        self.bytesReceived = bytesReceived
        self.totalBytes = totalBytes
    }
}

/// 导入进度回调：协调器按节流环转发（首次必达，增量达环值再转发）。
public typealias ScreenshotEditorImportProgressHandler =
    @Sendable (ScreenshotEditorImportProgress) -> Void

/// 一次导入的取入结果：帧描述 + 可选字节正文。
/// `data` 出现时其长度必须与帧描述字节数一致（协调器提交前核验）；
/// 仅描述导入（data 为 nil）适用于像素字节由上游托管的来源
/// （如 T48 帧装配），额度按帧描述字节数计。
public struct ScreenshotEditorImportedFrame: Sendable, Hashable {
    /// 导入帧描述（目标 / 尺寸 / 字节数 / 摘要 / 时间戳）。
    public let descriptor: ScreenshotFrameDescriptor
    /// 取入字节正文（可缺省；出现时须非空且长度与描述字节数一致）。
    public let data: Data?

    /// 公开构造（一致性由协调器在提交前核验）。
    public init(descriptor: ScreenshotFrameDescriptor, data: Data? = nil) {
        self.descriptor = descriptor
        self.data = data
    }
}

/// 后台导入源缝隙：异步取入一帧，须协作响应任务取消
/// （取消后确定性抛错，不回传迟到帧）；进度以累计字节口径回调，
/// 须单调不减。导入期间旧会话保持可用，失败不影响当前会话。
public protocol ScreenshotEditorImportSource: Sendable {
    /// 取入指定源的一帧（描述与可选字节正文）。
    func importFrame(
        _ request: ScreenshotEditorImportRequest,
        progress: @escaping ScreenshotEditorImportProgressHandler
    ) async throws -> ScreenshotEditorImportedFrame
}

// MARK: - 预览生成

/// 缩略图生成缝隙：由源帧描述生成预览信息（不回传像素正文）。
/// 实现须满足预览最长边不超过 `maxPixelDimension`，并协作响应取消。
public protocol ScreenshotEditorThumbnailGenerating: Sendable {
    /// 为源帧生成预览（尺寸、字节数与摘要）。
    func makePreview(
        source: ScreenshotFrameDescriptor,
        maxPixelDimension: Int
    ) async throws -> ScreenshotEditorPreviewInfo
}

// MARK: - 原图编码

/// 编码输入：源帧描述 + 归一化导出区域 + 元素清单的纯值描述
/// （内核不做像素运算；元素含视口外隐藏元素，由编码器按视口裁剪）。
public struct ScreenshotEditorCodecInput: Sendable, Hashable {
    /// 源帧描述。
    public let sourceFrame: ScreenshotFrameDescriptor
    /// 导出区域（当前视口，归一化矩形）。
    public let viewport: ScreenshotEditorNormalizedRect
    /// 标注元素清单（有序，含隐藏元素）。
    public let elements: [ScreenshotEditorElement]
    /// 目标格式。
    public let format: ScreenshotEditorExportFormat

    /// 公开构造。
    public init(
        sourceFrame: ScreenshotFrameDescriptor,
        viewport: ScreenshotEditorNormalizedRect,
        elements: [ScreenshotEditorElement],
        format: ScreenshotEditorExportFormat
    ) {
        self.sourceFrame = sourceFrame
        self.viewport = viewport
        self.elements = elements
        self.format = format
    }
}

/// 编码输出：目标格式字节与编码后像素尺寸（须与导出区域像素口径一致，
/// 由 App 接线层真实编解码器保证；内核只校验非空与正尺寸）。
public struct ScreenshotEditorCodecOutput: Sendable, Hashable {
    /// 目标格式字节正文（非空由协调器在提交前核验）。
    public let data: Data
    /// 编码后像素宽度。
    public let width: Int
    /// 编码后像素高度。
    public let height: Int

    /// 公开构造。
    public init(data: Data, width: Int, height: Int) {
        self.data = data
        self.width = width
        self.height = height
    }
}

/// 编解码缝隙：以纯值描述编码原图字节，须协作响应任务取消
/// （取消后确定性抛错，不回传迟到字节）；失败以结构化错误回传。
public protocol ScreenshotEditorCodec: Sendable {
    /// 编码为目标格式字节与像素尺寸。
    func encode(_ input: ScreenshotEditorCodecInput) async throws -> ScreenshotEditorCodecOutput
}
