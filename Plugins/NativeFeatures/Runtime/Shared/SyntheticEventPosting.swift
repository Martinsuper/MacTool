import CoreGraphics

/// 合成事件投递与识别标记（滚动插件与截图长截图自动滚动共用）。
/// 标记写入 `eventSourceUserData`，输入监听识别后跳过以防反馈回路；
/// 置于 Shared 层避免截图模块反向依赖滚动控制器的具体类型。
enum SyntheticEventPoster {
    static let marker: Int64 = 0x4d54_4c49_4e50_5554

    static func postSynthetic(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: marker)
        event.post(tap: .cgSessionEventTap)
    }

    static func isSynthetic(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == marker
    }
}
