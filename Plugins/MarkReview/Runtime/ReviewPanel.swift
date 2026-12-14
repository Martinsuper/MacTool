import AppKit

/// 评审浮窗：非激活 NSPanel，浮于所有 Space（含全屏 Space）。
/// 唤起走 orderFrontRegardless（不激活应用、不切换 Space）；
/// 用户点击成为 key 后由管理器恢复 Regular 激活策略以便编辑
/// （与旧版 macos_present_without_activating / on_window_became_key 对等）。
final class ReviewPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
