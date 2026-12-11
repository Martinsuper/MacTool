//
// ScreenshotSessionTypes.swift
// MacTool 插件平台 · FeaturePlugins 模块 · ScreenshotSession
//
// 截图采集会话值类型（T48，docs/plugin-implementation-tasks.md T48）：
// - 显示器/窗口信息、采集目标、帧描述与帧字节上限策略均为纯值类型，
//   不携带像素正文；窗口仅保留归属应用标签、标题摘要与边界矩形；
// - 会话记录由会话协调器签发：状态依次为已创建、采集中、已捕获，
//   并可收敛到已结束/已取消两个终态；帧在已捕获后非空，取消时必空；
// - 本文件仅导入 Foundation 与 PluginSDK，不依赖平台服务层类型，
//   平台层原始类型由 App 接线层映射为本层值类型。
//

import Foundation
import PluginSDK

// MARK: - 尺寸与边界

/// 画面尺寸（宽高，口径由采集后端在接入时冻结，本层只传递数值）。
public struct ScreenshotSize: Sendable, Hashable {
    /// 宽度。
    public let width: Int
    /// 高度。
    public let height: Int

    /// 公开构造；正数校验由会话协调器在接收后端数据时执行。
    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

/// 窗口边界矩形（原点与尺寸均为整数口径，不依赖图形框架类型）。
public struct ScreenshotBounds: Sendable, Hashable {
    /// 左边界横坐标。
    public let x: Int
    /// 上边界纵坐标。
    public let y: Int
    /// 宽度。
    public let width: Int
    /// 高度。
    public let height: Int

    /// 公开构造；宽高正数校验由会话协调器在接收后端数据时执行。
    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// 边界矩形对应的画面尺寸。
    public var size: ScreenshotSize {
        ScreenshotSize(width: width, height: height)
    }
}

// MARK: - 显示器与窗口信息

/// 显示器信息：标识、标签与尺寸，不含画面内容。
public struct ScreenshotDisplayInfo: Sendable, Hashable {
    /// 显示器标识（后端句柄）。
    public let id: String
    /// 显示器标签（无标签的后端可用标识兜底）。
    public let label: String
    /// 显示器尺寸。
    public let size: ScreenshotSize
    /// 是否为主显示器。
    public let isMain: Bool

    /// 公开构造。
    public init(id: String, label: String, size: ScreenshotSize, isMain: Bool = false) {
        self.id = id
        self.label = label
        self.size = size
        self.isMain = isMain
    }
}

/// 窗口信息：标识、所属应用标签、标题摘要与边界矩形，不含窗口内容正文。
public struct ScreenshotWindowInfo: Sendable, Hashable {
    /// 窗口标识（后端句柄）。
    public let id: String
    /// 所属应用标签（后端不可得时为空字符串）。
    public let owningApplicationLabel: String
    /// 标题摘要（仅元数据摘要，不回传标题正文）。
    public let titleDigest: String
    /// 窗口边界矩形。
    public let bounds: ScreenshotBounds

    /// 公开构造。
    public init(
        id: String,
        owningApplicationLabel: String,
        titleDigest: String,
        bounds: ScreenshotBounds
    ) {
        self.id = id
        self.owningApplicationLabel = owningApplicationLabel
        self.titleDigest = titleDigest
        self.bounds = bounds
    }
}

// MARK: - 采集目标

/// 单帧采集目标：显示器或窗口二选一。
public enum ScreenshotTarget: Sendable, Hashable {
    /// 指定显示器。
    case display(id: String)
    /// 指定窗口。
    case window(id: String)

    /// 目标标识。
    public var identifier: String {
        switch self {
        case .display(let id), .window(let id): return id
        }
    }

    /// 是否为显示器目标。
    public var isDisplay: Bool {
        if case .display = self { return true }
        return false
    }
}

// MARK: - 帧描述与字节上限策略

/// 单帧描述：目标、宽高、字节数、内容摘要与时间戳，不含像素正文。
public struct ScreenshotFrameDescriptor: Sendable, Hashable {
    /// 采集目标。
    public let target: ScreenshotTarget
    /// 画面宽度。
    public let width: Int
    /// 画面高度。
    public let height: Int
    /// 帧字节数（单帧正文口径字节量）。
    public let byteCount: Int64
    /// 内容摘要（由采集缝隙对帧内容计算的确定性摘要）。
    public let contentDigest: String
    /// 采集时间戳（采集时钟毫秒）。
    public let capturedAtMilliseconds: Int64

    /// 画面尺寸。
    public var size: ScreenshotSize {
        ScreenshotSize(width: width, height: height)
    }

    /// 公开构造；一致性与上限校验由会话协调器在交付前执行。
    public init(
        target: ScreenshotTarget,
        width: Int,
        height: Int,
        byteCount: Int64,
        contentDigest: String,
        capturedAtMilliseconds: Int64
    ) {
        self.target = target
        self.width = width
        self.height = height
        self.byteCount = byteCount
        self.contentDigest = contentDigest
        self.capturedAtMilliseconds = capturedAtMilliseconds
    }
}

/// 帧字节上限策略：单帧字节数不得超过该上限，超限拒绝交付。
public struct ScreenshotFrameByteLimitPolicy: Sendable, Hashable {
    /// 单帧字节数上限（必须 ≥ 1）。
    public let maxBytes: Int64

    /// 公开构造：上限必须为正数，否则抛 `PluginError`（invalidState）。
    public init(maxBytes: Int64) throws {
        guard maxBytes >= 1 else {
            throw PluginError.invalidState("帧字节上限必须 ≥ 1（maxBytes: \(maxBytes)）")
        }
        self.init(uncheckedMaxBytes: maxBytes)
    }

    /// 未校验构造（已校验的常量在编译期以此建立）。
    private init(uncheckedMaxBytes: Int64) {
        self.maxBytes = uncheckedMaxBytes
    }

    /// 标准策略：单帧上限 64 MiB（67_108_864 字节）。
    public static let standard = ScreenshotFrameByteLimitPolicy(uncheckedMaxBytes: 67_108_864)
}

// MARK: - 会话状态与记录

/// 截图会话状态：已创建 → 采集中 → 已捕获，并可收敛到已结束/已取消终态。
public enum ScreenshotSessionStatus: String, CaseIterable, Sendable, Hashable, Codable {
    /// 已创建：已完成权限与目标核验、覆盖窗口已呈现，尚未采集。
    case created
    /// 采集中：单帧采集进行中。
    case capturing
    /// 已捕获：恰一次采集已完成并保留帧描述。
    case captured
    /// 已结束：会话正常终结（覆盖窗口令牌已关闭恰一次）。
    case ended
    /// 已取消：会话取消收敛，必不保留帧。
    case cancelled

    /// 是否为终态（已结束/已取消之后不再迁移）。
    public var isTerminal: Bool {
        self == .ended || self == .cancelled
    }
}

/// 截图会话记录：协调器签发的会话快照（值类型，查询时返回副本）。
public struct ScreenshotSessionRecord: Sendable, Hashable {
    /// 会话标识（不透明、永不复用）。
    public let sessionID: SessionID
    /// 采集目标。
    public let target: ScreenshotTarget
    /// 当前状态。
    public let status: ScreenshotSessionStatus
    /// 已捕获帧描述；未捕获或已取消时为空，已结束保留已捕获帧。
    public let frame: ScreenshotFrameDescriptor?
    /// 创建时间戳（注入时钟的单调毫秒读数）。
    public let createdAtMilliseconds: Int64
    /// 覆盖窗口令牌（呈现成功后非空；终结后令牌已关闭不复用）。
    public let overlayToken: ScreenshotOverlayToken?

    /// 公开构造（通常由会话协调器签发）。
    public init(
        sessionID: SessionID,
        target: ScreenshotTarget,
        status: ScreenshotSessionStatus,
        frame: ScreenshotFrameDescriptor? = nil,
        createdAtMilliseconds: Int64,
        overlayToken: ScreenshotOverlayToken? = nil
    ) {
        self.sessionID = sessionID
        self.target = target
        self.status = status
        self.frame = frame
        self.createdAtMilliseconds = createdAtMilliseconds
        self.overlayToken = overlayToken
    }
}
