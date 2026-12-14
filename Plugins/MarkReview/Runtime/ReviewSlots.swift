import Foundation

/// 钉位槽位常量与标签（抄录旧版 bridge.rs；独立文件以控制管理器类体长度）。
enum ReviewSlots {
    /// 同时打开的评审窗口上限（超限窗口置 over_limit 提示一次）。
    static let maxReviewWindows = 6
    /// 钉位紧凑尺寸与边距。
    static let compactWidth: Double = 440
    static let compactHeight: Double = 620
    static let slotMargin: Double = 10
    /// 钉位自动吸附的曼哈顿距离阈值。
    static let snapDistance: Double = 48
    /// 程序化几何变更的抑制吸附期（毫秒）。
    static let programmaticSuppressMs: Int64 = 800

    /// 槽位尝试顺序（pin_next 取首个空闲）。
    static let order = [
        "top-right", "top-left", "bottom-right", "bottom-left",
        "middle-right", "middle-left", "top-center", "bottom-center"
    ]

    /// 槽位中文标签（与旧版 slot_label 一致）。
    static func label(_ slot: String) -> String {
        switch slot {
        case "top-left": "左上"
        case "top-center": "顶部居中"
        case "top-right": "右上"
        case "middle-left": "左中"
        case "middle-right": "右中"
        case "bottom-left": "左下"
        case "bottom-center": "底部居中"
        case "bottom-right": "右下"
        default: slot
        }
    }
}
