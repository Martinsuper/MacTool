//
// ScreenshotEditorTypes.swift
// MacTool 插件平台 · PluginKernel 模块 · ScreenshotEditor
//
// 截图编辑会话值类型（T49-01~04，docs/plugin-implementation-tasks.md T49）：
// - 归一化坐标（点 / 增量 / 矩形）一律在构造层校验有限性与值域，
//   解码路径同样校验（手工 Codable），非法值以 PluginError
//   （invalidState）拒绝，绝不进入会话状态；
// - 标注元素三类（文本 / 矩形 / 箭头）均为纯值，坐标均为归一化值域，
//   供原生与声明式两种表现层消费同一模型（无 UI 类型泄漏）；
// - 会话快照（元素 + 裁剪 + 版本 + 缩放 + 源帧头）Codable 往返全等，
//   版本口径由协调器在恢复时核验；
// - 本文件仅导入 Foundation 与 PluginSDK，不导入 AppKit / ImageIO，
//   图像编解码与导入经注入缝隙（ScreenshotEditorSeams）。
//

import Foundation
import PluginSDK

// MARK: - 归一化坐标

/// 归一化单点：x、y 均须有限且在 0...1。
public struct ScreenshotEditorNormalizedPoint: Sendable, Hashable {
    /// 横坐标（归一化）。
    public let x: Double
    /// 纵坐标（归一化）。
    public let y: Double

    /// 公开构造：坐标须有限且在 0...1，否则抛 `PluginError`（invalidState）。
    public init(x: Double, y: Double) throws {
        guard x.isFinite, y.isFinite else {
            throw PluginError.invalidState("归一化坐标必须为有限数（x: \(x), y: \(y)）")
        }
        guard (0...1).contains(x), (0...1).contains(y) else {
            throw PluginError.invalidState("归一化坐标必须在 0...1（x: \(x), y: \(y)）")
        }
        self.x = x
        self.y = y
    }
}

extension ScreenshotEditorNormalizedPoint: Codable {
    private enum CodingKeys: String, CodingKey {
        case x
        case y
    }

    /// 解码路径同样执行有限性与范围校验，非法快照结构化拒绝。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let x = try container.decode(Double.self, forKey: .x)
        let y = try container.decode(Double.self, forKey: .y)
        guard x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "归一化坐标非法（有限性或 0...1 值域）"))
        }
        self.x = x
        self.y = y
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(x, forKey: .x)
        try container.encode(y, forKey: .y)
    }
}

/// 归一化位移增量：分量有限且在 -1...1（移动后坐标由元素构造复核）。
public struct ScreenshotEditorNormalizedDelta: Sendable, Hashable {
    /// 横向增量（归一化）。
    public let dx: Double
    /// 纵向增量（归一化）。
    public let dy: Double

    /// 公开构造：分量须有限且在 -1...1，否则抛 `PluginError`（invalidState）。
    public init(dx: Double, dy: Double) throws {
        guard dx.isFinite, dy.isFinite else {
            throw PluginError.invalidState("归一化增量必须为有限数（dx: \(dx), dy: \(dy)）")
        }
        guard (-1...1).contains(dx), (-1...1).contains(dy) else {
            throw PluginError.invalidState("归一化增量必须在 -1...1（dx: \(dx), dy: \(dy)）")
        }
        self.dx = dx
        self.dy = dy
    }
}

/// 归一化矩形：非空、有限、范围合法、面积为正（裁剪区域值）。
public struct ScreenshotEditorNormalizedRect: Sendable, Hashable {
    /// 左边界（归一化）。
    public let x: Double
    /// 上边界（归一化）。
    public let y: Double
    /// 宽度（归一化，正数）。
    public let width: Double
    /// 高度（归一化，正数）。
    public let height: Double

    /// 右边界（归一化，构造时已保证 ≤ 1）。
    public var maxX: Double { x + width }
    /// 下边界（归一化，构造时已保证 ≤ 1）。
    public var maxY: Double { y + height }
    /// 面积（构造时保证为正数）。
    public var area: Double { width * height }

    /// 容差：浮点误差下右/下边界允许超出 1 至多 1e-9。
    private static let edgeTolerance = 1e-9

    /// 公开构造：各分量须有限；x、y ≥ 0；宽高 > 0（面积为正）；
    /// 右/下边界 ≤ 1（容差 1e-9），否则抛 `PluginError`（invalidState）。
    public init(x: Double, y: Double, width: Double, height: Double) throws {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite else {
            throw PluginError.invalidState("归一化矩形分量必须为有限数")
        }
        guard x >= 0, y >= 0 else {
            throw PluginError.invalidState("归一化矩形原点不能为负数（x: \(x), y: \(y)）")
        }
        guard width > 0, height > 0 else {
            throw PluginError.invalidState(
                "归一化矩形宽高必须为正数（width: \(width), height: \(height)）")
        }
        guard x + width <= 1 + Self.edgeTolerance, y + height <= 1 + Self.edgeTolerance else {
            throw PluginError.invalidState(
                "归一化矩形超出单位范围（maxX: \(x + width), maxY: \(y + height)）")
        }
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// 全幅矩形（0, 0, 1, 1）：无裁剪时的视口。
    public static let full = ScreenshotEditorNormalizedRect(
        uncheckedX: 0, uncheckedY: 0, uncheckedWidth: 1, uncheckedHeight: 1)

    /// 已通过校验的内部构造（编译期常量）。
    private init(uncheckedX x: Double, uncheckedY y: Double,
                 uncheckedWidth width: Double, uncheckedHeight height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

extension ScreenshotEditorNormalizedRect: Codable {
    private enum CodingKeys: String, CodingKey {
        case x
        case y
        case width
        case height
    }

    /// 解码路径同样执行非空 / 有限 / 范围 / 面积校验。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let x = try container.decode(Double.self, forKey: .x)
        let y = try container.decode(Double.self, forKey: .y)
        let width = try container.decode(Double.self, forKey: .width)
        let height = try container.decode(Double.self, forKey: .height)
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite,
            x >= 0, y >= 0, width > 0, height > 0,
            x + width <= 1 + Self.edgeTolerance,
            y + height <= 1 + Self.edgeTolerance else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "归一化矩形非法（空、非有限或超出单位范围）"))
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
}

/// 闭区间交集的边界（内部投影计算用）：min ≤ max，边触碰时宽高可为 0。
struct ScreenshotEditorClosedBounds: Sendable, Hashable {
    let minX: Double
    let minY: Double
    let maxX: Double
    let maxY: Double
}

extension ScreenshotEditorNormalizedRect {
    /// 与另一矩形的闭区间交集边界；无交集（严格分离）返回 nil。
    /// 边触碰（max == 对方 min）视为相交、宽高可为 0。
    func closedIntersection(with other: ScreenshotEditorNormalizedRect)
        -> ScreenshotEditorClosedBounds? {
        let lowX = max(x, other.x)
        let lowY = max(y, other.y)
        let highX = min(maxX, other.maxX)
        let highY = min(maxY, other.maxY)
        guard lowX <= highX, lowY <= highY else { return nil }
        return ScreenshotEditorClosedBounds(minX: lowX, minY: lowY, maxX: highX, maxY: highY)
    }

    /// 点是否落在闭区间内部（含边界）。
    func containsClosed(point: ScreenshotEditorNormalizedPoint) -> Bool {
        point.x >= x && point.x <= maxX && point.y >= y && point.y <= maxY
    }
}

// MARK: - 视口投影值（裁剪后坐标）

/// 视口相对坐标点：分量有限即可，可超出 0...1（投影观测值，不回写状态）。
public struct ScreenshotEditorViewportPoint: Sendable, Hashable {
    /// 视口相对横坐标。
    public let x: Double
    /// 视口相对纵坐标。
    public let y: Double

    /// 公开构造：分量须有限，否则抛 `PluginError`（invalidState）。
    public init(x: Double, y: Double) throws {
        guard x.isFinite, y.isFinite else {
            throw PluginError.invalidState("视口坐标必须为有限数（x: \(x), y: \(y)）")
        }
        self.x = x
        self.y = y
    }
}

/// 视口相对坐标矩形：分量有限、宽高非负（部分掩膜的投影矩形可部分越界）。
public struct ScreenshotEditorViewportRect: Sendable, Hashable {
    /// 左边界（视口相对）。
    public let x: Double
    /// 上边界（视口相对）。
    public let y: Double
    /// 宽度（视口相对，非负）。
    public let width: Double
    /// 高度（视口相对，非负）。
    public let height: Double

    /// 公开构造：分量须有限且宽高非负，否则抛 `PluginError`（invalidState）。
    public init(x: Double, y: Double, width: Double, height: Double) throws {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite else {
            throw PluginError.invalidState("视口矩形分量必须为有限数")
        }
        guard width >= 0, height >= 0 else {
            throw PluginError.invalidState(
                "视口矩形宽高不能为负数（width: \(width), height: \(height)）")
        }
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// 视口投影后的标注元素类型：坐标为视口相对值（部分越界保留原值）。
public enum ScreenshotEditorProjectedElementKind: Sendable, Hashable {
    /// 文本标注（锚点已投影）。
    case text(anchor: ScreenshotEditorViewportPoint, text: String)
    /// 矩形标注（交集矩形已投影）。
    case rectangle(rect: ScreenshotEditorViewportRect)
    /// 箭头标注（两端点已投影）。
    case arrow(
        from: ScreenshotEditorViewportPoint, to: ScreenshotEditorViewportPoint)
}

/// 视口投影后的标注元素（元素完全在裁剪区外时投影为空，元素本身仍保留）。
public struct ScreenshotEditorProjectedElement: Sendable, Hashable {
    /// 元素标识。
    public let id: ScreenshotEditorElementID
    /// 投影类型与坐标。
    public let kind: ScreenshotEditorProjectedElementKind

    /// 公开构造。
    public init(id: ScreenshotEditorElementID, kind: ScreenshotEditorProjectedElementKind) {
        self.id = id
        self.kind = kind
    }
}

// MARK: - 标注元素

/// 标注元素标识：非空不透明字符串（调用方生成，会话内唯一）。
public struct ScreenshotEditorElementID: Sendable, Hashable {
    /// 标识原始值（非空，最长 256 字节）。
    public let rawValue: String

    /// 公开构造：原始值须非空且 ≤ 256 字节，否则抛 `PluginError`（invalidState）。
    public init(_ rawValue: String) throws {
        guard !rawValue.isEmpty else {
            throw PluginError.invalidState("标注元素标识不能为空")
        }
        guard rawValue.utf8.count <= 256 else {
            throw PluginError.invalidState("标注元素标识超过 256 字节")
        }
        self.rawValue = rawValue
    }
}

extension ScreenshotEditorElementID: Codable {
    /// 解码路径同样执行非空与长度校验。
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        guard !rawValue.isEmpty, rawValue.utf8.count <= 256 else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "标注元素标识非法（空或超过 256 字节）"))
        }
        self.rawValue = rawValue
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// 标注元素类型：文本、矩形、箭头三类值（坐标均为归一化值域）。
public enum ScreenshotEditorElementKind: Sendable, Hashable, Codable {
    /// 文本标注：锚点与文本正文（正文构造时校验非空且长度有界）。
    case text(anchor: ScreenshotEditorNormalizedPoint, text: String)
    /// 矩形标注：归一化矩形（非空、面积为正）。
    case rectangle(rect: ScreenshotEditorNormalizedRect)
    /// 箭头标注：起点与终点（允许水平/垂直/零长退化，不另校验）。
    case arrow(from: ScreenshotEditorNormalizedPoint, to: ScreenshotEditorNormalizedPoint)
}

/// 标注元素值：标识 + 类型；文本正文长度在构造时校验，非空且 ≤ 512 码点。
public struct ScreenshotEditorElement: Sendable, Hashable {
    /// 元素标识（会话内唯一）。
    public let id: ScreenshotEditorElementID
    /// 元素类型与坐标。
    public let kind: ScreenshotEditorElementKind

    /// 文本正文上限（Unicode 码点）。
    public static let maxTextCodePoints = 512

    /// 公开构造：文本类型时正文须非空且 ≤ 512 码点，
    /// 否则抛 `PluginError`（invalidState）；其余类型坐标已由值类型保证。
    public init(id: ScreenshotEditorElementID, kind: ScreenshotEditorElementKind) throws {
        if case .text(_, let text) = kind {
            guard !text.isEmpty else {
                throw PluginError.invalidState("文本标注正文不能为空")
            }
            guard text.unicodeScalars.count <= Self.maxTextCodePoints else {
                throw PluginError.invalidState(
                    "文本标注正文超过 \(Self.maxTextCodePoints) 码点")
            }
        }
        self.id = id
        self.kind = kind
    }

    /// 按归一化增量平移后的新元素（值语义，不改原值）；
    /// 平移后坐标超出单位范围时抛 `PluginError`（invalidState）。
    public func moved(by delta: ScreenshotEditorNormalizedDelta) throws -> ScreenshotEditorElement {
        let movedKind: ScreenshotEditorElementKind
        switch kind {
        case .text(let anchor, let text):
            movedKind = .text(
                anchor: try ScreenshotEditorNormalizedPoint(
                    x: anchor.x + delta.dx, y: anchor.y + delta.dy),
                text: text)
        case .rectangle(let rect):
            movedKind = .rectangle(rect: try ScreenshotEditorNormalizedRect(
                x: rect.x + delta.dx, y: rect.y + delta.dy,
                width: rect.width, height: rect.height))
        case .arrow(let from, let to):
            movedKind = .arrow(
                from: try ScreenshotEditorNormalizedPoint(
                    x: from.x + delta.dx, y: from.y + delta.dy),
                to: try ScreenshotEditorNormalizedPoint(
                    x: to.x + delta.dx, y: to.y + delta.dy))
        }
        return try ScreenshotEditorElement(id: id, kind: movedKind)
    }

    /// 元素在归一化平面上的闭区间边界（文本为单点、箭头为包围盒）。
    var closedBounds: ScreenshotEditorClosedBounds {
        switch kind {
        case .text(let anchor, _):
            return ScreenshotEditorClosedBounds(
                minX: anchor.x, minY: anchor.y, maxX: anchor.x, maxY: anchor.y)
        case .rectangle(let rect):
            return ScreenshotEditorClosedBounds(
                minX: rect.x, minY: rect.y, maxX: rect.maxX, maxY: rect.maxY)
        case .arrow(let from, let to):
            return ScreenshotEditorClosedBounds(
                minX: Swift.min(from.x, to.x), minY: Swift.min(from.y, to.y),
                maxX: Swift.max(from.x, to.x), maxY: Swift.max(from.y, to.y))
        }
    }
}

extension ScreenshotEditorElement: Codable {
    private enum CodingKeys: String, CodingKey {
        case id
        case kind
    }

    /// 解码路径复核文本正文约束（坐标值域由嵌套值类型解码复核）。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(ScreenshotEditorElementID.self, forKey: .id)
        let kind = try container.decode(ScreenshotEditorElementKind.self, forKey: .kind)
        if case .text(_, let text) = kind,
            text.isEmpty || text.unicodeScalars.count > Self.maxTextCodePoints {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "文本标注正文非法（空或超过上限）"))
        }
        self.id = id
        self.kind = kind
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
    }
}

// MARK: - 源帧头（快照序列化用）

/// 源帧头：快照内承载的帧描述序列化形态（目标 / 尺寸 / 摘要 / 时间戳）。
/// `ScreenshotFrameDescriptor` 本身无 Codable，由本类型桥接快照编解码。
public struct ScreenshotEditorFrameHeader: Sendable, Hashable {
    /// 目标标识。
    public let targetIdentifier: String
    /// 是否为窗口目标（false 为显示器目标）。
    public let targetIsWindow: Bool
    /// 画面宽度。
    public let width: Int
    /// 画面高度。
    public let height: Int
    /// 帧字节数（单帧正文口径字节量）。
    public let byteCount: Int64
    /// 内容摘要。
    public let contentDigest: String
    /// 采集时间戳（采集时钟毫秒）。
    public let capturedAtMilliseconds: Int64

    /// 公开构造：标识与摘要非空、尺寸与字节数为正、时间戳非负，
    /// 否则抛 `PluginError`（invalidState）。
    public init(
        targetIdentifier: String,
        targetIsWindow: Bool,
        width: Int,
        height: Int,
        byteCount: Int64,
        contentDigest: String,
        capturedAtMilliseconds: Int64
    ) throws {
        guard !targetIdentifier.isEmpty else {
            throw PluginError.invalidState("源帧目标标识不能为空")
        }
        guard width > 0, height > 0 else {
            throw PluginError.invalidState("源帧尺寸必须为正数")
        }
        guard byteCount >= 1 else {
            throw PluginError.invalidState("源帧字节数必须为正数")
        }
        guard !contentDigest.isEmpty else {
            throw PluginError.invalidState("源帧内容摘要不能为空")
        }
        guard capturedAtMilliseconds >= 0 else {
            throw PluginError.invalidState("源帧时间戳不能为负数")
        }
        self.targetIdentifier = targetIdentifier
        self.targetIsWindow = targetIsWindow
        self.width = width
        self.height = height
        self.byteCount = byteCount
        self.contentDigest = contentDigest
        self.capturedAtMilliseconds = capturedAtMilliseconds
    }

    /// 桥接为 T48 帧描述值。
    public var descriptor: ScreenshotFrameDescriptor {
        ScreenshotFrameDescriptor(
            target: targetIsWindow
                ? .window(id: targetIdentifier) : .display(id: targetIdentifier),
            width: width,
            height: height,
            byteCount: byteCount,
            contentDigest: contentDigest,
            capturedAtMilliseconds: capturedAtMilliseconds)
    }

    /// 由 T48 帧描述桥接构造（校验口径同公开构造）。
    public init(descriptor: ScreenshotFrameDescriptor) throws {
        try self.init(
            targetIdentifier: descriptor.target.identifier,
            targetIsWindow: !descriptor.target.isDisplay,
            width: descriptor.width,
            height: descriptor.height,
            byteCount: descriptor.byteCount,
            contentDigest: descriptor.contentDigest,
            capturedAtMilliseconds: descriptor.capturedAtMilliseconds)
    }
}

extension ScreenshotEditorFrameHeader: Codable {
    private enum CodingKeys: String, CodingKey {
        case targetIdentifier
        case targetIsWindow
        case width
        case height
        case byteCount
        case contentDigest
        case capturedAtMilliseconds
    }

    /// 解码路径复用公开构造校验，非法帧头结构化拒绝。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let targetIdentifier = try container.decode(String.self, forKey: .targetIdentifier)
        let targetIsWindow = try container.decode(Bool.self, forKey: .targetIsWindow)
        let width = try container.decode(Int.self, forKey: .width)
        let height = try container.decode(Int.self, forKey: .height)
        let byteCount = try container.decode(Int64.self, forKey: .byteCount)
        let contentDigest = try container.decode(String.self, forKey: .contentDigest)
        let capturedAt = try container.decode(Int64.self, forKey: .capturedAtMilliseconds)
        guard !targetIdentifier.isEmpty, width > 0, height > 0, byteCount >= 1,
            !contentDigest.isEmpty, capturedAt >= 0 else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath,
                      debugDescription: "源帧头非法（标识/摘要/尺寸/字节/时间戳）"))
        }
        self.targetIdentifier = targetIdentifier
        self.targetIsWindow = targetIsWindow
        self.width = width
        self.height = height
        self.byteCount = byteCount
        self.contentDigest = contentDigest
        self.capturedAtMilliseconds = capturedAt
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(targetIdentifier, forKey: .targetIdentifier)
        try container.encode(targetIsWindow, forKey: .targetIsWindow)
        try container.encode(width, forKey: .width)
        try container.encode(height, forKey: .height)
        try container.encode(byteCount, forKey: .byteCount)
        try container.encode(contentDigest, forKey: .contentDigest)
        try container.encode(capturedAtMilliseconds, forKey: .capturedAtMilliseconds)
    }
}

// MARK: - 预览信息

/// 预览信息：缩略图缝隙产出的尺寸与字节数（不含像素正文）。
public struct ScreenshotEditorPreviewInfo: Sendable, Hashable {
    /// 预览宽度（像素）。
    public let width: Int
    /// 预览高度（像素）。
    public let height: Int
    /// 预览字节数（计入会话内存额度）。
    public let byteCount: Int64
    /// 预览内容摘要。
    public let contentDigest: String

    /// 公开构造：宽高与字节数为正、摘要非空，
    /// 否则抛 `PluginError`（invalidState）。
    public init(width: Int, height: Int, byteCount: Int64, contentDigest: String) throws {
        guard width > 0, height > 0 else {
            throw PluginError.invalidState("预览尺寸必须为正数")
        }
        guard byteCount >= 1 else {
            throw PluginError.invalidState("预览字节数必须为正数")
        }
        guard !contentDigest.isEmpty else {
            throw PluginError.invalidState("预览内容摘要不能为空")
        }
        self.width = width
        self.height = height
        self.byteCount = byteCount
        self.contentDigest = contentDigest
    }
}

// MARK: - 会话状态与额度策略

/// 编辑会话状态：空闲 → 编辑中 → 导出中，并可收敛到已关闭终态。
public enum ScreenshotEditorSessionStatus: String, CaseIterable, Sendable, Hashable, Codable {
    /// 空闲：已建会、尚未装配源帧（不可标注/导出/导入）。
    case idle
    /// 编辑中：已装配源帧，可标注、裁剪、缩放、导入、预览与导出。
    case editing
    /// 导出中：一次导出在途（其间编辑类变更一律拒绝）。
    case exporting
    /// 已关闭：终态（导出成功或显式关闭后到达；已导出租约不受其影响）。
    case closed

    /// 是否为终态。
    public var isTerminal: Bool { self == .closed }
}

/// 编辑会话额度策略（可注入；缺省对齐既有额度口径）：
/// 会话字节总量上限对齐每插件资源额度（256 MiB，`ResourceObjectLimits`），
/// 预览字节上限对齐内存工作集阈值（8 MiB），导入进度节流环对齐
/// 协议分块上限（256 KiB）。
public struct ScreenshotEditorLimits: Sendable, Hashable {
    /// 会话字节总量上限（源帧 + 标注序列化 + 预览；导入在途字节另计峰值）。
    public let maxSessionBytes: Int64
    /// 单次预览字节上限。
    public let maxPreviewBytes: Int64
    /// 撤销/重做栈深度上限（每栈）。
    public let maxHistoryDepth: Int
    /// 导入进度转发节流环（累计字节增量达到该值才转发一次；0 = 每次转发）。
    public let importProgressThrottleBytes: Int64

    /// 1.0 缺省额度：会话 256 MiB、预览 8 MiB、栈深 100、节流环 256 KiB。
    public static let defaults = ScreenshotEditorLimits(
        uncheckedMaxSessionBytes: 256 * 1024 * 1024,
        uncheckedMaxPreviewBytes: 8 * 1024 * 1024,
        uncheckedHistoryDepth: 100,
        uncheckedThrottleBytes: Int64(ProtocolQuotas.maxChunkBytes))

    /// 公开构造：字节上限与栈深须 ≥ 1、节流环须 ≥ 0，
    /// 否则抛 `PluginError`（invalidState）。
    public init(
        maxSessionBytes: Int64,
        maxPreviewBytes: Int64,
        maxHistoryDepth: Int,
        importProgressThrottleBytes: Int64
    ) throws {
        guard maxSessionBytes >= 1 else {
            throw PluginError.invalidState("会话字节上限必须 ≥ 1")
        }
        guard maxPreviewBytes >= 1 else {
            throw PluginError.invalidState("预览字节上限必须 ≥ 1")
        }
        guard maxHistoryDepth >= 1 else {
            throw PluginError.invalidState("历史栈深上限必须 ≥ 1")
        }
        guard importProgressThrottleBytes >= 0 else {
            throw PluginError.invalidState("导入进度节流环不能为负数")
        }
        self.init(
            uncheckedMaxSessionBytes: maxSessionBytes,
            uncheckedMaxPreviewBytes: maxPreviewBytes,
            uncheckedHistoryDepth: maxHistoryDepth,
            uncheckedThrottleBytes: importProgressThrottleBytes)
    }

    /// 已通过校验的内部构造。
    private init(
        uncheckedMaxSessionBytes: Int64,
        uncheckedMaxPreviewBytes: Int64,
        uncheckedHistoryDepth: Int,
        uncheckedThrottleBytes: Int64
    ) {
        self.maxSessionBytes = uncheckedMaxSessionBytes
        self.maxPreviewBytes = uncheckedMaxPreviewBytes
        self.maxHistoryDepth = uncheckedHistoryDepth
        self.importProgressThrottleBytes = uncheckedThrottleBytes
    }
}

// MARK: - 会话记录（查询快照）

/// 编辑会话记录：协调器签发的只读快照（值类型；`memoryUsageBytes` 为
/// 已提交字节口径，不含导入在途字节，后者在途量由协调器实时查询提供）。
public struct ScreenshotEditorSessionRecord: Sendable, Hashable {
    /// 编辑会话标识（不透明、永不复用）。
    public let sessionID: SessionID
    /// 当前状态。
    public let status: ScreenshotEditorSessionStatus
    /// 会话版本（每次可编辑内容变更单调递增；状态切换与预览生成不递增）。
    public let version: Int64
    /// 源帧描述（空闲时为空；装配后非空，关闭后保留）。
    public let sourceFrame: ScreenshotFrameDescriptor?
    /// 有序标注元素列表（隐藏元素同样保留于列表与序列化中）。
    public let elements: [ScreenshotEditorElement]
    /// 裁剪区域（空表示全幅视口）。
    public let crop: ScreenshotEditorNormalizedRect?
    /// 画布缩放倍率（0.1...8.0，缺省 1.0）。
    public let zoomScale: Double
    /// 当前预览信息（源帧更换后失效为空，由预览缝隙重新生成）。
    public let preview: ScreenshotEditorPreviewInfo?
    /// 已提交内存字节量（源帧字节 + 标注序列化字节 + 预览字节）。
    public let memoryUsageBytes: Int64
    /// 创建时间戳（注入时钟单调毫秒读数）。
    public let createdAtMilliseconds: Int64

    /// 公开构造（通常由会话协调器签发）。
    public init(
        sessionID: SessionID,
        status: ScreenshotEditorSessionStatus,
        version: Int64,
        sourceFrame: ScreenshotFrameDescriptor? = nil,
        elements: [ScreenshotEditorElement] = [],
        crop: ScreenshotEditorNormalizedRect? = nil,
        zoomScale: Double = 1,
        preview: ScreenshotEditorPreviewInfo? = nil,
        memoryUsageBytes: Int64 = 0,
        createdAtMilliseconds: Int64
    ) {
        self.sessionID = sessionID
        self.status = status
        self.version = version
        self.sourceFrame = sourceFrame
        self.elements = elements
        self.crop = crop
        self.zoomScale = zoomScale
        self.preview = preview
        self.memoryUsageBytes = memoryUsageBytes
        self.createdAtMilliseconds = createdAtMilliseconds
    }

    /// 当前视口：裁剪区域或全幅（0, 0, 1, 1）。
    public var viewportRect: ScreenshotEditorNormalizedRect {
        crop ?? .full
    }

    /// 按标识查询元素（不存在返回 nil）。
    public func element(_ elementID: ScreenshotEditorElementID) -> ScreenshotEditorElement? {
        elements.first { $0.id == elementID }
    }

    /// 元素在当前视口下是否可见（闭区间相交口径；未知标识为不可见）。
    public func isElementVisible(_ elementID: ScreenshotEditorElementID) -> Bool {
        projectedElement(elementID) != nil
    }

    /// 元素投影到当前视口后的值；元素完全在裁剪区外时返回 nil
    /// （元素本体仍保留于 `elements` 与快照序列化中）。
    public func projectedElement(_ elementID: ScreenshotEditorElementID)
        -> ScreenshotEditorProjectedElement? {
        guard let element = element(elementID) else { return nil }
        let viewport = viewportRect
        switch element.kind {
        case .text(let anchor, let text):
            guard viewport.containsClosed(point: anchor) else { return nil }
            guard let projected = try? viewportPoint(anchor, in: viewport) else { return nil }
            return ScreenshotEditorProjectedElement(
                id: element.id, kind: .text(anchor: projected, text: text))
        case .rectangle(let rect):
            guard let intersection = rect.closedIntersection(with: viewport) else { return nil }
            guard let projected = try? viewportRect(
                bounds: intersection, in: viewport) else { return nil }
            return ScreenshotEditorProjectedElement(
                id: element.id, kind: .rectangle(rect: projected))
        case .arrow(let from, let to):
            let bounds = element.closedBounds
            guard boundsIntersects(bounds, viewport: viewport) else { return nil }
            guard let projectedFrom = try? viewportPoint(from, in: viewport),
                let projectedTo = try? viewportPoint(to, in: viewport) else { return nil }
            return ScreenshotEditorProjectedElement(
                id: element.id, kind: .arrow(from: projectedFrom, to: projectedTo))
        }
    }

    /// 点由归一化坐标换算为视口相对坐标：(p - origin) / size。
    private func viewportPoint(
        _ point: ScreenshotEditorNormalizedPoint,
        in viewport: ScreenshotEditorNormalizedRect
    ) throws -> ScreenshotEditorViewportPoint {
        try ScreenshotEditorViewportPoint(
            x: (point.x - viewport.x) / viewport.width,
            y: (point.y - viewport.y) / viewport.height)
    }

    /// 闭区间边界由归一化坐标换算为视口相对坐标矩形。
    private func viewportRect(
        bounds: ScreenshotEditorClosedBounds,
        in viewport: ScreenshotEditorNormalizedRect
    ) throws -> ScreenshotEditorViewportRect {
        try ScreenshotEditorViewportRect(
            x: (bounds.minX - viewport.x) / viewport.width,
            y: (bounds.minY - viewport.y) / viewport.height,
            width: (bounds.maxX - bounds.minX) / viewport.width,
            height: (bounds.maxY - bounds.minY) / viewport.height)
    }

    /// 闭区间包围盒与视口是否相交（含边触碰）。
    private func boundsIntersects(
        _ bounds: ScreenshotEditorClosedBounds,
        viewport: ScreenshotEditorNormalizedRect
    ) -> Bool {
        bounds.minX <= viewport.maxX && bounds.maxX >= viewport.x
            && bounds.minY <= viewport.maxY && bounds.maxY >= viewport.y
    }
}

// MARK: - 导出格式与结果值

/// 原图导出格式（至少含 PNG / JPEG 两类）。
public enum ScreenshotEditorExportFormat: String, CaseIterable, Sendable, Hashable, Codable {
    /// PNG（无损）。
    case png
    /// JPEG（有损压缩）。
    case jpeg

    /// 媒体类型（资源面媒体元数据口径）。
    public var mediaType: String {
        switch self {
        case .png: return "image/png"
        case .jpeg: return "image/jpeg"
        }
    }

    /// 文件扩展名。
    public var fileExtension: String { rawValue }
}

/// 导出消费者交接描述：宿主为其签发结果作用域租约（交接先于生产者释放）。
public struct ScreenshotEditorExportConsumer: Sendable {
    /// 消费者插件命名空间。
    public let pluginID: PluginID
    /// 消费者操作标识。
    public let operationID: OperationID
    /// 交接用途（非空，≤ 128 码点）。
    public let purpose: String
    /// 消费者租约时长毫秒（nil 表示不设期限）。
    public let durationMilliseconds: Int64?
    /// 消费者结果作用域（租约登记于此；可缺省）。
    public let targetScope: ManagedPluginScope?

    /// 公开构造：用途非空且 ≤ 128 码点、时长（出现时）≥ 1 毫秒，
    /// 否则抛 `PluginError`（invalidState）。
    public init(
        pluginID: PluginID,
        operationID: OperationID,
        purpose: String,
        durationMilliseconds: Int64? = nil,
        targetScope: ManagedPluginScope? = nil
    ) throws {
        guard !purpose.isEmpty else {
            throw PluginError.invalidState("导出消费者用途不能为空")
        }
        guard purpose.unicodeScalars.count <= 128 else {
            throw PluginError.invalidState("导出消费者用途超过 128 码点")
        }
        if let durationMilliseconds, durationMilliseconds < 1 {
            throw PluginError.invalidState("导出消费者租约时长必须 ≥ 1 毫秒")
        }
        self.pluginID = pluginID
        self.operationID = operationID
        self.purpose = purpose
        self.durationMilliseconds = durationMilliseconds
        self.targetScope = targetScope
    }
}

/// 导出结果：密封资源 + 生产者租约（只读）+ 可选消费者租约（结果作用域）。
/// 租约由资源面托管引用计数，会话关闭不影响其存活。
public struct ScreenshotEditorExportResult: Sendable, Hashable {
    /// 编辑会话标识。
    public let sessionID: SessionID
    /// 导出时刻的会话版本。
    public let sessionVersion: Int64
    /// 导出格式。
    public let format: ScreenshotEditorExportFormat
    /// 已密封不可变资源。
    public let sealed: SealedResource
    /// 生产者只读租约（调用方持有，负责释放）。
    public let producerLease: ResourceLease
    /// 消费者结果作用域租约（未指定消费者时为空）。
    public let consumerLease: ResourceLease?
    /// 编码后像素宽度（裁剪视口像素口径，由编解码缝隙回传）。
    public let pixelWidth: Int
    /// 编码后像素高度。
    public let pixelHeight: Int
    /// 导出视口（归一化区域）。
    public let viewport: ScreenshotEditorNormalizedRect
    /// 参与导出的元素总数（含视口外隐藏元素，渲染由编解码器按视口裁剪）。
    public let elementCount: Int

    /// 公开构造。
    public init(
        sessionID: SessionID,
        sessionVersion: Int64,
        format: ScreenshotEditorExportFormat,
        sealed: SealedResource,
        producerLease: ResourceLease,
        consumerLease: ResourceLease?,
        pixelWidth: Int,
        pixelHeight: Int,
        viewport: ScreenshotEditorNormalizedRect,
        elementCount: Int
    ) {
        self.sessionID = sessionID
        self.sessionVersion = sessionVersion
        self.format = format
        self.sealed = sealed
        self.producerLease = producerLease
        self.consumerLease = consumerLease
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.viewport = viewport
        self.elementCount = elementCount
    }
}

/// 后台导入结果：提交后的会话记录与进度节流计数（可观测断言口径）。
public struct ScreenshotEditorImportOutcome: Sendable, Hashable {
    /// 提交后的会话记录。
    public let session: ScreenshotEditorSessionRecord
    /// 导入源实际发出的进度次数。
    public let receivedProgressCount: Int
    /// 经节流环后转发给调用方的进度次数。
    public let forwardedProgressCount: Int
    /// 导入帧字节数（源帧字节口径）。
    public let importedByteCount: Int64

    /// 公开构造。
    public init(
        session: ScreenshotEditorSessionRecord,
        receivedProgressCount: Int,
        forwardedProgressCount: Int,
        importedByteCount: Int64
    ) {
        self.session = session
        self.receivedProgressCount = receivedProgressCount
        self.forwardedProgressCount = forwardedProgressCount
        self.importedByteCount = importedByteCount
    }
}
