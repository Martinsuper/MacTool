import SwiftUI
import LaunchAtLogin

struct AppOverviewView: View {
  let onOpenPermissions: () -> Void
  @State private var permissions = AppPermissions.shared

  var body: some View {
    MTSettingsSection("常用功能", footer: "所有功能都由 MacTool 统一管理。关闭某项功能后，已有设置会保留。") {
      FeatureToggleRow(id: .clipboard, title: "剪贴板", symbol: "doc.on.clipboard",
                       detail: "保存复制记录、固定内容和快捷短语")
      Divider()
      FeatureToggleRow(id: .scroll, title: "鼠标与滚动", symbol: "computermouse",
                       detail: "平滑滚动、方向调整和鼠标按键绑定")
      Divider()
      FeatureToggleRow(id: .launcher, title: "启动器", symbol: "square.grid.2x2",
                       detail: "通过快捷键打开、切换或隐藏应用")
      Divider()
      FeatureToggleRow(id: .menuBar, title: "菜单栏整理", symbol: "menubar.rectangle",
                       detail: "收起不常用的菜单栏图标")
      Divider()
      FeatureToggleRow(id: .screenshot, title: "截图", symbol: "camera.viewfinder",
                       detail: "快捷键截取屏幕区域或窗口，自动进入剪贴板历史")
    }
    MTSettingsSection("系统权限") {
      HStack(spacing: 10) {
        Image(systemName: permissions.accessibility ? "checkmark.shield" : "lock.shield")
          .font(.title2).foregroundStyle(.tint)
        VStack(alignment: .leading, spacing: 2) {
          Text(permissions.accessibility ? "辅助功能已就绪" : "部分功能等待授权")
            .font(.system(size: 13, weight: .medium))
          Text("自动粘贴和鼠标增强需要辅助功能权限。")
            .font(.caption).foregroundStyle(.secondary)
        }
        Spacer()
        Button("管理权限…", action: onOpenPermissions)
          .accessibilityIdentifier("overview-permissions")
      }
    }
    MTSettingsSection("启动") {
      LaunchAtLogin.Toggle("登录时启动 MacTool")
    }
    .onAppear { permissions.refresh() }
  }
}

private struct FeatureToggleRow: View {
  let id: FeatureID
  let title: String
  let symbol: String
  let detail: String
  @State private var enabled: Bool

  init(id: FeatureID, title: String, symbol: String, detail: String) {
    self.id = id
    self.title = title
    self.symbol = symbol
    self.detail = detail
    _enabled = State(initialValue: FeatureFlags.isEnabled(id))
  }

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: symbol).font(.system(size: 16)).foregroundStyle(.tint)
        .frame(width: 28)
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(.system(size: 13, weight: .medium))
        Text(detail).font(.caption).foregroundStyle(.secondary)
      }
      Spacer(minLength: 16)
      Toggle(title, isOn: $enabled)
        .labelsHidden()
        .toggleStyle(.switch)
        .accessibilityIdentifier("feature-toggle-\(id.rawValue)")
    }
    .padding(.vertical, 1)
    .onChange(of: enabled) { _, value in
      MacToolAppDelegate.shared?.setFeatureEnabled(id, enabled: value)
    }
    .onAppear { enabled = FeatureFlags.isEnabled(id) }
  }
}

struct FeatureStatusView: View {
  let id: FeatureID
  let onOpenPermissions: () -> Void
  @State private var permissions = AppPermissions.shared
  @State private var enabled: Bool

  init(id: FeatureID, onOpenPermissions: @escaping () -> Void) {
    self.id = id
    self.onOpenPermissions = onOpenPermissions
    _enabled = State(initialValue: FeatureFlags.isEnabled(id))
  }

  var body: some View {
    if !enabled {
      status("此功能已关闭，设置仍会保留。", symbol: "pause.circle") {
        Button("启用功能") {
          MacToolAppDelegate.shared?.setFeatureEnabled(id, enabled: true)
          enabled = FeatureFlags.isEnabled(id)
        }
      }
    } else if id == .screenshot && !permissions.screenRecording {
      status("截图等待“屏幕录制”授权。", symbol: "lock.shield") {
        Button("管理权限…", action: onOpenPermissions)
      }
    } else if (id == .scroll || id == .clipboard) && !permissions.accessibility {
      status(id == .scroll ? "鼠标增强等待辅助功能授权。" : "历史记录可用；自动粘贴需要辅助功能授权。",
             symbol: "lock.shield") {
        Button("管理权限…", action: onOpenPermissions)
      }
    }
  }

  private func status<Action: View>(_ text: String, symbol: String,
                                    @ViewBuilder action: () -> Action) -> some View {
    HStack(spacing: 10) {
      Label(text, systemImage: symbol).font(.system(size: 12)).foregroundStyle(.secondary)
      Spacer(minLength: 4)
      action().controlSize(.small)
    }
    .padding(10)
    .background(Color.accentColor.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    .onAppear {
      enabled = FeatureFlags.isEnabled(id)
      permissions.refresh()
    }
  }
}
