//
// LongShotStitchPlanner.swift
// MacTool 插件平台 · FeaturePlugins 模块 · BusinessPlugins/LongShotPin
//
// 长截图拼接规划（T50，docs/plugin-implementation-tasks.md T50）：
// - 纯逻辑：帧按纵向偏移置放，重叠区逐行摘要必须一致，间隙拒绝；
//   入口不排序（调用方按滚动捕获顺序传入），输出段计划确定性生成；
// - 帧描述只携带逐行摘要（字符串），不携带像素正文；语义合法性
//   （非负偏移、非零高、摘要非空、偏移严格单调、首帧偏移为 0）
//   由规划器统一校验并以结构化 details 定位行段，帧值构造仅存储；
// - 本文件仅导入 Foundation 与 PluginSDK，不导入生产 Screenshot
//   Feature；帧来源到 T49 编辑器帧描述的映射归 App 接线层。
//

import Foundation
import PluginSDK

// MARK: - 帧标识与帧行描述

/// 长截图帧标识：非空不透明字符串（调用方生成，单次拼接内唯一）。
public struct LongShotPinFrameID: Sendable, Hashable {
    /// 标识原始值（非空，最长 256 字节）。
    public let rawValue: String

    /// 公开构造：原始值须非空且 ≤ 256 字节，否则抛 `PluginError`（invalidState）。
    public init(_ rawValue: String) throws {
        guard !rawValue.isEmpty else {
            throw PluginError.invalidState("长截图帧标识不能为空")
        }
        guard rawValue.utf8.count <= 256 else {
            throw PluginError.invalidState("长截图帧标识超过 256 字节")
        }
        self.rawValue = rawValue
    }
}

extension LongShotPinFrameID: Codable {
    /// 解码路径同样执行非空与长度校验。
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        guard !rawValue.isEmpty, rawValue.utf8.count <= 256 else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "长截图帧标识非法（空或超过 256 字节）"))
        }
        self.rawValue = rawValue
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// 长截图帧行描述：一帧在拼接画布上的纵向位置与逐行摘要。
/// 逐行摘要为每行内容的确定性摘要字符串（由上游对像素行计算，
/// 本层只比较相等性，不理解摘要算法）；`rowDigests` 元素数即行数。
public struct LongShotFrameRowDescriptor: Sendable, Hashable {
    /// 帧标识（单次拼接内唯一，由规划器校验）。
    public let frameID: LongShotPinFrameID
    /// 纵向偏移：该帧首行在目标画布中的行号（规划器要求 ≥ 0）。
    public let verticalOffset: Int
    /// 逐行摘要（元素数 = 行数；零行即零高，规划器拒绝）。
    public let rowDigests: [String]

    /// 行数（逐行摘要元素数）。
    public var rowCount: Int { rowDigests.count }

    /// 公开构造：仅存储三字段。语义校验（偏移非负与非零高、摘要
    /// 非空、偏移严格单调、首帧偏移为 0、标识不重复）统一由
    /// `LongShotStitchPlanner.plan(frames:)` 执行并结构化拒绝，
    /// 以便失败定位到具体帧与行段。
    public init(
        frameID: LongShotPinFrameID,
        verticalOffset: Int,
        rowDigests: [String]
    ) {
        self.frameID = frameID
        self.verticalOffset = verticalOffset
        self.rowDigests = rowDigests
    }
}

// MARK: - 输出段计划

/// 拼接输出段：一段目标行由单个源帧的连续行范围提供。
/// 完全被既有覆盖包含的帧不产生段（其行已由先前帧提供）。
public struct LongShotStitchSegment: Sendable, Hashable {
    /// 提供本段的源帧标识。
    public let sourceFrameID: LongShotPinFrameID
    /// 源行起点（源帧内的行号，闭区间）。
    public let sourceStartRow: Int
    /// 源行终点（开区间，不含）。
    public let sourceEndRowExclusive: Int
    /// 目标行起点（拼接画布内的行号，闭区间）。
    public let targetStartRow: Int

    /// 本段行数。
    public var rowCount: Int { sourceEndRowExclusive - sourceStartRow }
    /// 目标行终点（开区间，不含）。
    public var targetEndRowExclusive: Int { targetStartRow + rowCount }

    /// 公开构造。
    public init(
        sourceFrameID: LongShotPinFrameID,
        sourceStartRow: Int,
        sourceEndRowExclusive: Int,
        targetStartRow: Int
    ) {
        self.sourceFrameID = sourceFrameID
        self.sourceStartRow = sourceStartRow
        self.sourceEndRowExclusive = sourceEndRowExclusive
        self.targetStartRow = targetStartRow
    }
}

/// 拼接计划：输出段、总高与源帧清单（按输入捕获顺序）。
/// 总高与段数均可观测；`sourceFrameIDs` 含完全重叠不产段的帧，
/// 供 App 接线层把拼接来源映射回 T49 编辑器帧描述。
public struct LongShotStitchPlan: Sendable, Hashable {
    /// 输出段（按目标行升序、互不重叠、连续覆盖 [0, totalHeight)）。
    public let segments: [LongShotStitchSegment]
    /// 拼接总高（行数）。
    public let totalHeight: Int
    /// 输入帧数（与 `sourceFrameIDs` 元素数一致）。
    public let frameCount: Int
    /// 源帧标识清单（输入顺序，含不产段的完全重叠帧）。
    public let sourceFrameIDs: [LongShotPinFrameID]

    /// 输出段数。
    public var segmentCount: Int { segments.count }

    /// 公开构造（通常由规划器签发）。
    public init(
        segments: [LongShotStitchSegment],
        totalHeight: Int,
        frameCount: Int,
        sourceFrameIDs: [LongShotPinFrameID]
    ) {
        self.segments = segments
        self.totalHeight = totalHeight
        self.frameCount = frameCount
        self.sourceFrameIDs = sourceFrameIDs
    }
}

// MARK: - 拼接规划器

/// 长截图拼接规划器：纯函数式规划，无状态、无副作用。
/// 校验顺序冻结：① 空帧组；② 逐帧基本项（负偏移、零高、偏移
/// 与行数溢出、空行摘要、标识重复，均按输入顺序）；③ 偏移严格
/// 单调；④ 按序置放时的间隙与重叠不一致（首帧偏移非 0 按间隙
/// 拒绝）。任一拒绝均以 `PluginError.invalidState` 表达，details
/// 含 `reason` 及定位字段（帧标识、行段起止），不回显行摘要正文。
public enum LongShotStitchPlanner {
    /// 规划拼接：返回确定性输出段计划；
    /// 拒绝情形（间隙 / 不一致 / 负偏移 / 零高 / 非单调等）抛
    /// `PluginError`（invalidState）并在 details 中定位行段。
    public static func plan(
        frames: [LongShotFrameRowDescriptor]
    ) throws -> LongShotStitchPlan {
        guard !frames.isEmpty else {
            throw rejection(reason: "emptyFrames", message: "拼接帧组不能为空")
        }

        // ② 逐帧基本项（按输入顺序，首个缺陷优先报告）。
        var seenFrameIDs = Set<LongShotPinFrameID>()
        for frame in frames {
            guard frame.verticalOffset >= 0 else {
                throw rejection(
                    reason: "negativeOffset", message: "帧纵向偏移不能为负数",
                    fields: [
                        "frameID": .string(frame.frameID.rawValue),
                        "verticalOffset": .number(.int(Int64(frame.verticalOffset)))
                    ])
            }
            guard frame.rowCount > 0 else {
                throw rejection(
                    reason: "zeroHeight", message: "帧行数为零（零高帧不可拼接）",
                    fields: ["frameID": .string(frame.frameID.rawValue)])
            }
            let end = frame.verticalOffset.addingReportingOverflow(frame.rowCount)
            guard !end.overflow else {
                throw rejection(
                    reason: "offsetOverflow", message: "帧偏移与行数之和溢出",
                    fields: ["frameID": .string(frame.frameID.rawValue)])
            }
            if let emptyIndex = frame.rowDigests.firstIndex(where: \.isEmpty) {
                throw rejection(
                    reason: "emptyRowDigest", message: "帧存在空行摘要",
                    fields: [
                        "frameID": .string(frame.frameID.rawValue),
                        "rowIndex": .number(.int(Int64(emptyIndex)))
                    ])
            }
            guard seenFrameIDs.insert(frame.frameID).inserted else {
                throw rejection(
                    reason: "duplicateFrameID", message: "帧标识重复",
                    fields: ["frameID": .string(frame.frameID.rawValue)])
            }
        }

        // ③ 偏移严格单调（捕获顺序即置放顺序，不排序）。
        for index in frames.indices.dropFirst() {
            let previous = frames[index - 1]
            let current = frames[index]
            guard current.verticalOffset > previous.verticalOffset else {
                throw rejection(
                    reason: "nonMonotonicOffset", message: "帧纵向偏移必须严格递增",
                    fields: [
                        "previousFrameID": .string(previous.frameID.rawValue),
                        "frameID": .string(current.frameID.rawValue),
                        "previousVerticalOffset": .number(
                            .int(Int64(previous.verticalOffset))),
                        "verticalOffset": .number(.int(Int64(current.verticalOffset)))
                    ])
            }
        }

        // ④ 按序置放：覆盖区恒为 [0, coveredEnd) 的连续区间
        // （间隙在接触拼接面的任何一步即被拒绝，不产生残缺计划）。
        var coverageDigests: [String] = []
        var coverageSources: [LongShotPinFrameID] = []
        var segments: [LongShotStitchSegment] = []

        for frame in frames {
            let frameStart = frame.verticalOffset
            let frameEnd = frameStart + frame.rowCount
            let coveredEnd = coverageDigests.count

            guard frameStart <= coveredEnd else {
                throw rejection(
                    reason: "gap", message: "帧间存在间隙（缺失行段）",
                    fields: [
                        "frameID": .string(frame.frameID.rawValue),
                        "missingStartRow": .number(.int(Int64(coveredEnd))),
                        "missingEndRowExclusive": .number(.int(Int64(frameStart)))
                    ])
            }

            let overlapEnd = min(frameEnd, coveredEnd)
            if overlapEnd > frameStart {
                try verifyOverlap(
                    frame: frame, overlapEnd: overlapEnd,
                    coverageDigests: coverageDigests,
                    coverageSources: coverageSources)
            }

            if frameEnd > coveredEnd {
                let sourceStart = coveredEnd - frameStart
                segments.append(LongShotStitchSegment(
                    sourceFrameID: frame.frameID,
                    sourceStartRow: sourceStart,
                    sourceEndRowExclusive: frame.rowCount,
                    targetStartRow: coveredEnd))
                coverageDigests.append(
                    contentsOf: frame.rowDigests[sourceStart...])
                coverageSources.append(
                    contentsOf: Array(repeating: frame.frameID,
                                      count: frame.rowCount - sourceStart))
            }
        }

        return LongShotStitchPlan(
            segments: segments,
            totalHeight: coverageDigests.count,
            frameCount: frames.count,
            sourceFrameIDs: frames.map(\.frameID))
    }

    /// 重叠一致性：首个不一致行起的连续不一致行段一并定位报告。
    private static func verifyOverlap(
        frame: LongShotFrameRowDescriptor,
        overlapEnd: Int,
        coverageDigests: [String],
        coverageSources: [LongShotPinFrameID]
    ) throws {
        var firstMismatch: Int?
        for targetRow in frame.verticalOffset..<overlapEnd
        where coverageDigests[targetRow] != frame.rowDigests[targetRow - frame.verticalOffset] {
            firstMismatch = targetRow
            break
        }
        guard let mismatchStart = firstMismatch else { return }

        var mismatchEnd = mismatchStart + 1
        while mismatchEnd < overlapEnd,
            coverageDigests[mismatchEnd]
                != frame.rowDigests[mismatchEnd - frame.verticalOffset] {
            mismatchEnd += 1
        }

        throw rejection(
            reason: "overlapMismatch", message: "重叠区逐行摘要不一致",
            fields: [
                "frameID": .string(frame.frameID.rawValue),
                "existingFrameID": .string(coverageSources[mismatchStart].rawValue),
                "targetStartRow": .number(.int(Int64(mismatchStart))),
                "targetEndRowExclusive": .number(.int(Int64(mismatchEnd))),
                "sourceStartRow": .number(
                    .int(Int64(mismatchStart - frame.verticalOffset))),
                "sourceEndRowExclusive": .number(
                    .int(Int64(mismatchEnd - frame.verticalOffset)))
            ])
    }

    /// 结构化拒绝：invalidState + reason 与定位字段（不含摘要正文）。
    private static func rejection(
        reason: String, message: String, fields: [String: JSONValue] = [:]
    ) -> PluginError {
        var details = fields
        details["reason"] = .string(reason)
        return PluginError.invalidState(message, details: .object(details))
    }
}
