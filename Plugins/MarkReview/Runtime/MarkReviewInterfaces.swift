import Foundation

/// 跨轨道契约（设计 §3.4 / §5.1 T0.1）：文档与结果数据类型、窗口呈现协议。
/// HTTP 桥、MCP 转发器与宿主命令只依赖 `ReviewPresenting` 操作窗口；
/// 窗口管理实现细节（钉位/降级/持久化）留在 ReviewWindowManager 内部。

/// 一次打开的文档载荷（与旧版 DocumentPayload 字段逐字对等）。
struct MarkReviewDocument: Codable, Sendable {
    /// Markdown 正文。
    var content: String
    /// 来源文件绝对路径（内存文档为 nil）。
    var filePath: String?
    /// 窗口标题提示（缺省时由文件名兜底）。
    var title: String?
    /// 待裁决请求的 ID（非等待打开为 nil）。
    var requestId: String?

    enum CodingKeys: String, CodingKey {
        case content
        case filePath = "file_path"
        case title
        case requestId = "request_id"
    }
}

/// 一次审阅的裁决结果（与旧版 ReviewResult 对等；MCP text 内容即其 JSON）。
struct MarkReviewResult: Codable, Sendable {
    /// 裁决状态：approved / changes_requested / cancelled。
    var status: String
    /// 用户编辑后的最终 Markdown。
    var content: String
    /// 批注（为空时为提出修改的意见，确认时为 nil）。
    var comment: String?
    /// 来源文件路径（内存文档为 nil）。
    var filePath: String?

    enum CodingKeys: String, CodingKey {
        case status
        case content
        case comment
        case filePath = "file_path"
    }
}

/// 审阅请求（HTTP /api/review 与 MCP 调用共用；wait_for_review 缺省 true）。
struct MarkReviewReviewRequest: Codable, Sendable {
    /// Markdown 正文（与 filePath 二选一）。
    var content: String?
    /// 本地 Markdown 文件绝对路径（与 content 二选一）。
    var filePath: String?
    /// 窗口标题提示。
    var title: String?
    /// 是否阻塞等待人工裁决（默认 true）。
    var waitForReview: Bool

    enum CodingKeys: String, CodingKey {
        case content
        case filePath = "file_path"
        case title
        case waitForReview = "wait_for_review"
    }

    init(content: String? = nil, filePath: String? = nil, title: String? = nil, waitForReview: Bool = true) {
        self.content = content
        self.filePath = filePath
        self.title = title
        self.waitForReview = waitForReview
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        content = try container.decodeIfPresent(String.self, forKey: .content)
        filePath = try container.decodeIfPresent(String.self, forKey: .filePath)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        waitForReview = try container.decodeIfPresent(Bool.self, forKey: .waitForReview) ?? true
    }
}

/// 评审列表条目（与旧版 ReviewListItem 对等，供 inbox 前端轮询）。
struct ReviewListItemData: Codable, Sendable {
    /// 窗口标签。
    var label: String
    /// 显示标题。
    var title: String?
    /// 是否已钉住。
    var pinned: Bool
    /// 钉位槽位（未钉为 nil）。
    var slot: String?
    /// 是否已降级。
    var degraded: Bool
    /// 已等待秒数。
    var waitingSecs: Int
    /// 条目状态文案口径（与旧版一致）。
    var state: String

    enum CodingKeys: String, CodingKey {
        case label
        case title
        case pinned
        case slot
        case degraded
        case waitingSecs = "waiting_secs"
        case state
    }
}

/// 单窗钉位状态（与前端 PinMeta 对等；字段名保持 snake_case）。
struct WindowPinStateData: Codable, Sendable {
    /// 关联待裁决请求（无等待请求为 nil）。
    var requestId: String?
    /// 是否已钉住。
    var pinned: Bool
    /// 钉位槽位。
    var slot: String?
    /// 是否展开。
    var expanded: Bool
    /// 是否已降级。
    var degraded: Bool
    /// 窗口创建时间（Unix 秒）。
    var createdAt: Int
    /// 创建时是否超并发上限（前端仅提示一次）。
    var overLimit: Bool

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case pinned
        case slot
        case expanded
        case degraded
        case createdAt = "created_at"
        case overLimit = "over_limit"
    }
}

/// 槽位占用条目（与旧版 SlotOccupancy 对等）。
struct SlotOccupancyData: Codable, Sendable {
    /// 槽位 ID。
    var slot: String
    /// 占用窗口标签。
    var label: String
    /// 占用窗口标题（缺省 nil）。
    var title: String?
}

/// 插件状态快照（宿主 status 命令输出）。
struct MarkReviewStatus: Codable, Sendable {
    /// 桥接服务是否运行。
    var running: Bool
    /// 当前打开的窗口标签。
    var windows: [String]
    /// 当前待裁决请求数。
    var pending: Int
}

/// 窗口呈现契约：HTTP 桥、宿主命令与 MCP 转发只依赖此协议操作窗口。
@MainActor
protocol ReviewPresenting: AnyObject {
    /// 打开一篇文档的审阅窗口并返回其标签；
    /// wait=true 时挂起至裁决完成返回结果，wait=false 时建窗后立即返回 nil 结果。
    /// 窗口被提前关闭时以 cancelled 结果兑现（不抛错）。
    func present(document: MarkReviewDocument, waitForReview: Bool) async throws -> (label: String, result: MarkReviewResult?)
    /// 打开（或聚焦已存在的）评审列表窗。
    func openInbox()
    /// 将指定标签的窗口带到前台并激活。
    func focusWindow(label: String)
    /// 当前评审窗口列表（供评审列表窗轮询）。
    func reviewList() -> [ReviewListItemData]
    /// 状态快照。
    func statusSnapshot() -> MarkReviewStatus
}

/// 桥接通道关闭错误（HTTP 层映射 500「审阅通道已关闭」）；
/// 正常取消（关窗/停用）走 cancelled 结果兑现，不经此错误。
enum ReviewBridgeError: Error, LocalizedError {
    case channelClosed

    var errorDescription: String? {
        switch self {
        case .channelClosed: "审阅通道已关闭"
        }
    }
}

/// 面向调用方/前端的结构化失败（消息原样透传，文案与旧版一致）。
struct MarkReviewBridgeFailure: Error, LocalizedError {
    /// 错误文本。
    var message: String

    var errorDescription: String? { message }
}
