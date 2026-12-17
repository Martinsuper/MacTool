import Foundation

/// 功能插件到宿主统一设置页的桥：生产插件进程（独立进程）经分布式通知请求宿主
/// 打开对应设置 tab 或权限页；UI 测试 harness 是单体宿主、无宿主进程，仍用插件内
/// UnifiedSettings 窗口。
enum HostSettingsBridge {
  /// 当前是否运行在 UI 测试 harness（单体宿主，无外部宿主进程）。
  static var isTestHarness: Bool {
    Bundle.main.object(forInfoDictionaryKey: "MacToolFeatureID") as? String == "test-harness"
  }

  /// 请求宿主打开统一设置页并切到指定插件 tab。
  static func openPluginSettings(pluginID: String) {
    post(["mactoolHostAction": "settings", "mactoolHostPluginID": pluginID])
  }

  /// 请求宿主打开统一设置页的「权限与系统」页。
  static func openPermissions() {
    post(["mactoolHostAction": "settings", "mactoolHostPage": "permissions"])
  }

  private static func post(_ userInfo: [String: String]) {
    DistributedNotificationCenter.default().post(
      name: Notification.Name("com.mactool.MacTool.activateExistingInstance"),
      object: nil,
      userInfo: userInfo
    )
  }
}
