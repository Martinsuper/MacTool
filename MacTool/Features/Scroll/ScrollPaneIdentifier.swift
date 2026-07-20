import Settings

// 滚动设置页的 PaneIdentifier(原定义在已删除的 PreferencesViewControllers+Pane.swift 中)。
// 供 ScrollController.openSettings() 调用 UnifiedSettings.show(.scrollScrolling) 使用。
extension Settings.PaneIdentifier {
  static let scrollScrolling = Self("scrollScrolling")
  static let scrollButtons = Self("scrollButtons")
}
