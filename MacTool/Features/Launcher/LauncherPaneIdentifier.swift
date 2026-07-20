import Settings

// 启动器设置页的 PaneIdentifier(原定义在已删除的 ShortcutListViewController+Pane.swift 中)。
// 供 LauncherController.openSettings() 调用 UnifiedSettings.show(.launcherApps) 使用。
extension Settings.PaneIdentifier {
  static let launcherApps = Self("launcherApps")
}
