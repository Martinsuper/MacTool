//
// ScreenshotEditorSessionSnapshot.swift
// MacTool 插件平台 · FeaturePlugins 模块 · ScreenshotEditor
//
// 编辑会话快照（自 ScreenshotEditorTypes.swift 拆出；T49-01~04，
// docs/plugin-implementation-tasks.md T49）：元素 + 裁剪 + 版本 + 缩放 +
// 源帧头的可恢复值，编解码往返全等，版本口径由协调器在恢复时核验。
// 本文件仅导入 Foundation 与 PluginSDK。
//

import Foundation
import PluginSDK

// MARK: - 会话快照（编解码与恢复载体）

/// 编辑会话快照：元素 + 裁剪 + 版本 + 缩放 + 源帧头的可恢复值。
/// 编解码往返全等；恢复时由协调器核验格式版本与会话版本。
public struct ScreenshotEditorSessionSnapshot: Sendable, Hashable {
    /// 快照格式版本（当前 1）。
    public static let currentFormatVersion = 1

    /// 格式版本。
    public let formatVersion: Int
    /// 原编辑会话标识（恢复时签发新会话标识，本值仅作溯源）。
    public let editorSessionID: SessionID
    /// 快照时刻的会话版本（恢复期望版本须与此一致）。
    public let sessionVersion: Int64
    /// 源帧头。
    public let sourceFrame: ScreenshotEditorFrameHeader
    /// 有序标注元素（含视口外隐藏元素）。
    public let elements: [ScreenshotEditorElement]
    /// 裁剪区域（空表示全幅）。
    public let crop: ScreenshotEditorNormalizedRect?
    /// 画布缩放倍率（0.1...8.0）。
    public let zoomScale: Double
    /// 原会话创建时间戳（溯源信息，恢复后不沿用）。
    public let createdAtMilliseconds: Int64

    /// 公开构造：版本非负、缩放落在 0.1...8.0 且有限，
    /// 否则抛 `PluginError`（invalidState）。
    public init(
        formatVersion: Int,
        editorSessionID: SessionID,
        sessionVersion: Int64,
        sourceFrame: ScreenshotEditorFrameHeader,
        elements: [ScreenshotEditorElement],
        crop: ScreenshotEditorNormalizedRect?,
        zoomScale: Double,
        createdAtMilliseconds: Int64
    ) throws {
        guard formatVersion >= 1 else {
            throw PluginError.invalidState("快照格式版本非法：\(formatVersion)")
        }
        guard sessionVersion >= 0 else {
            throw PluginError.invalidState("快照会话版本不能为负数")
        }
        guard zoomScale.isFinite,
            ScreenshotEditorSessionSnapshot.zoomRange.contains(zoomScale) else {
            throw PluginError.invalidState("缩放倍率非法（须有限且在 0.1...8.0）")
        }
        self.formatVersion = formatVersion
        self.editorSessionID = editorSessionID
        self.sessionVersion = sessionVersion
        self.sourceFrame = sourceFrame
        self.elements = elements
        self.crop = crop
        self.zoomScale = zoomScale
        self.createdAtMilliseconds = createdAtMilliseconds
    }

    /// 缩放倍率合法范围（闭区间）。
    static let zoomRange: ClosedRange<Double> = 0.1...8.0

    /// 编码为 JSON 数据（键序确定）；编码失败结构化拒绝。
    public func encodedData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            return try encoder.encode(self)
        } catch {
            throw PluginError.invalidState("会话快照编码失败")
        }
    }

    /// 从 JSON 数据解码；任一字段非法（坐标/矩形/帧头/缩放/版本）结构化拒绝，
    /// 绝不产生半套恢复状态。
    public static func decoded(from data: Data) throws -> ScreenshotEditorSessionSnapshot {
        do {
            return try JSONDecoder().decode(ScreenshotEditorSessionSnapshot.self, from: data)
        } catch let error as PluginError {
            throw error
        } catch {
            throw PluginError.invalidState("会话快照解码失败（数据非法或版本结构不符）")
        }
    }
}

extension ScreenshotEditorSessionSnapshot: Codable {
    private enum CodingKeys: String, CodingKey {
        case formatVersion
        case editorSessionID
        case sessionVersion
        case sourceFrame
        case elements
        case crop
        case zoomScale
        case createdAtMilliseconds
    }

    /// 解码路径复用公开构造校验（版本 / 缩放），嵌套值各自复核。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let formatVersion = try container.decode(Int.self, forKey: .formatVersion)
        let editorSessionID = try container.decode(SessionID.self, forKey: .editorSessionID)
        let sessionVersion = try container.decode(Int64.self, forKey: .sessionVersion)
        let sourceFrame = try container.decode(
            ScreenshotEditorFrameHeader.self, forKey: .sourceFrame)
        let elements = try container.decode(
            [ScreenshotEditorElement].self, forKey: .elements)
        let crop = try container.decodeIfPresent(
            ScreenshotEditorNormalizedRect.self, forKey: .crop)
        let zoomScale = try container.decode(Double.self, forKey: .zoomScale)
        let createdAt = try container.decode(Int64.self, forKey: .createdAtMilliseconds)
        guard formatVersion >= 1, sessionVersion >= 0, zoomScale.isFinite,
            ScreenshotEditorSessionSnapshot.zoomRange.contains(zoomScale) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "快照版本或缩放非法"))
        }
        self.formatVersion = formatVersion
        self.editorSessionID = editorSessionID
        self.sessionVersion = sessionVersion
        self.sourceFrame = sourceFrame
        self.elements = elements
        self.crop = crop
        self.zoomScale = zoomScale
        self.createdAtMilliseconds = createdAt
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(formatVersion, forKey: .formatVersion)
        try container.encode(editorSessionID, forKey: .editorSessionID)
        try container.encode(sessionVersion, forKey: .sessionVersion)
        try container.encode(sourceFrame, forKey: .sourceFrame)
        try container.encode(elements, forKey: .elements)
        if let crop {
            try container.encode(crop, forKey: .crop)
        } else {
            try container.encodeNil(forKey: .crop)
        }
        try container.encode(zoomScale, forKey: .zoomScale)
        try container.encode(createdAtMilliseconds, forKey: .createdAtMilliseconds)
    }
}
