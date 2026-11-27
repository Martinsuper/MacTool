import SwiftUI

struct PermissionsSettingsView: View {
  @State private var permissions = AppPermissions.shared

  var body: some View {
    HStack {
      Button("重新检测权限") { permissions.refresh() }
        .accessibilityIdentifier("permissions-refresh")
      Spacer()
    }
    MTSettingsSection("辅助功能", footer: "读取剪贴板历史和启动应用不需要此权限，未授权时仍可使用。") {
      permissionHeader("用于自动粘贴、平滑滚动和鼠标按键操作。", granted: permissions.accessibility)
      HStack {
        Button(permissions.accessibility ? "打开系统设置…" : "前往授权…") {
          permissions.requestAccessibility()
        }
        .accessibilityIdentifier("permissions-accessibility-settings")
        Spacer()
        Text("系统设置 → 隐私与安全性 → 辅助功能")
          .font(.caption).foregroundStyle(.secondary)
      }
    }
    MTSettingsSection("输入监控 · 按需开启", footer: "仅部分鼠标设备的扩展按键需要。使用普通滚动和剪贴板时无需为此授权。") {
      permissionHeader("允许读取支持设备的扩展输入。", granted: permissions.inputMonitoring)
      HStack {
        Button("打开输入监控设置…") { permissions.requestInputMonitoring() }
        Button("重新连接设备") { permissions.retryDeviceAccess() }
      }
      if permissions.deviceAccessNeedsAttention {
        Label("鼠标设备连接受限。授权后请重新连接设备；如果仍未生效，请退出并重新打开 MacTool。",
              systemImage: "exclamationmark.circle")
          .font(.caption).foregroundStyle(.secondary)
      }
    }
    MTSettingsSection("屏幕录制", footer: "截取屏幕画面时需要。未授权时截图功能不可用，其他功能不受影响。") {
      permissionHeader("允许 MacTool 读取屏幕画面以完成截图。", granted: permissions.screenRecording)
      HStack {
        Button("打开屏幕录制设置…") { permissions.requestScreenRecording() }
          .accessibilityIdentifier("permissions-screen-recording-settings")
        Spacer()
        Text("系统设置 → 隐私与安全性 → 屏幕录制")
          .font(.caption).foregroundStyle(.secondary)
      }
    }
    MTSettingsSection("Finder 自动化", footer: "首次钉住 Finder 图片或上传 Finder 文件时，系统会询问是否允许读取选中的项目。") {
      Button("打开自动化设置…") { permissions.openAutomationSettings() }
    }
    MTSettingsSection("通知 · 可选", footer: "系统通知不影响剪贴板记录、应用启动和鼠标增强。") {
      Button("开启通知…") { AppNotificationAuthorization.request() }
      if let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications?id=\(Bundle.main.bundleIdentifier ?? "")") {
        Link("打开通知设置…", destination: url)
      }
    }
    MTSettingsSection("授权遇到问题") {
      Text("请确认授权列表中的 MacTool 来自“应用程序”文件夹。如果列表里有旧副本，可在系统设置中移除旧条目，再添加当前版本。")
        .font(.system(size: 13)).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      HStack {
        Spacer()
        Button("在访达中显示当前应用") {
          NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        }
      }
    }
    .onAppear { permissions.refresh() }
  }

  private func permissionHeader(_ explanation: String, granted: Bool) -> some View {
    HStack(alignment: .top, spacing: 16) {
      Text(explanation).font(.system(size: 13))
      Spacer()
      Label(granted ? "已授权" : "未授权", systemImage: granted ? "checkmark.circle.fill" : "circle")
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(granted ? Color.green : .secondary)
        .fixedSize()
    }
  }
}
