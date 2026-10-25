import SwiftUI

struct SettingsRootView: View {
  @Binding var selection: SettingsPaneID

  var body: some View {
    NavigationSplitView {
      VStack(alignment: .leading, spacing: 0) {
        HStack(spacing: 11) {
          Image(systemName: "square.stack.3d.up.fill")
            .font(.system(size: 22, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 42, height: 42)
            .background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: 13))
          VStack(alignment: .leading, spacing: 3) {
            Text("MacTool").font(.system(size: 17, weight: .bold))
            Text("你的 Mac，得心应手").font(.system(size: 11)).foregroundStyle(.secondary)
          }
        }
        .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 16)
        List(selection: $selection) {
          ForEach(SettingsPaneID.Group.allCases) { group in
            Section(group.title) {
              ForEach(panes(in: group)) { pane in
                Label {
                  Text(pane.title).font(.system(size: 13, weight: selection == pane ? .semibold : .regular))
                } icon: {
                  Image(systemName: pane.systemImage)
                    .foregroundStyle(selection == pane ? Color.white : .secondary)
                    .frame(width: 22)
                }
                .padding(.vertical, 2)
                .tag(pane)
                .accessibilityIdentifier("settings-sidebar-\(pane.rawValue)")
              }
            }
          }
        }
        .listStyle(.sidebar)
        .accessibilityIdentifier("settings-sidebar")
        Divider().padding(.horizontal, 20)
        Label("所有偏好，集中于此", systemImage: "slider.horizontal.3")
          .font(.system(size: 11)).foregroundStyle(.tertiary)
          .padding(20)
      }
      .navigationSplitViewColumnWidth(min: 220, ideal: 230, max: 260)
    } detail: {
      detail
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
    .frame(
      minWidth: MTSettingsMetrics.sidebarWidth + MTSettingsMetrics.contentWidth,
      minHeight: MTSettingsMetrics.windowContentHeight
    )
    .accessibilityIdentifier("settings-root")
  }

  private func panes(in group: SettingsPaneID.Group) -> [SettingsPaneID] {
    SettingsPaneID.allCases.filter { $0.group == group }
  }

  @ViewBuilder
  private var detail: some View {
    switch selection {
    case .clipboardGeneral:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        GeneralSettingsPane().mtLegacySettingsSurface()
      }
    case .clipboardStorage:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        StorageSettingsPane().mtLegacySettingsSurface()
      }
    case .clipboardRules:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        IgnoreSettingsPane().mtLegacySettingsSurface()
        AdvancedSettingsPane().mtLegacySettingsSurface()
      }
    case .clipboardPins:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        PinsSettingsPane()
          .environment(AppState.shared)
          .modelContainer(Storage.shared.container)
          .mtLegacySettingsSurface()
      }
    case .clipboardQuickPhrases:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        QuickPhrasesSettingsPane()
          .environment(AppState.shared)
          .modelContainer(Storage.shared.container)
          .mtLegacySettingsSurface()
      }
    case .clipboardAppearance:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        AppearanceSettingsPane().mtLegacySettingsSurface()
      }
    case .input:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        ScrollingSettingsView(embedded: true)

      }
    case .buttons:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        ButtonsSettingsView(embedded: true)
      }
    case .launcherShortcuts:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        LauncherGeneralView(embedded: true)
      }
    case .launcher:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        LauncherAppListView(embedded: true)

      }
    case .menuBarGeneral:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        MenuBarSettingsView(embedded: true)
      }
    case .about:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        AboutPage()
      }
    }
  }
}

private struct SettingsPage<Content: View>: View {
  let title: String
  let identifier: String
  @ViewBuilder let content: Content

  private var pageDescription: String {
    switch SettingsPaneID(rawValue: identifier) {
    case .clipboardGeneral: return "让每一次复制与粘贴，都更顺手。"
    case .clipboardStorage: return "管理历史记录的容量、保留时间与数据。"
    case .clipboardRules: return "选择需要记录的内容，保护不想留下的信息。"
    case .clipboardPins: return "把常用内容固定下来，随时取用。"
    case .clipboardQuickPhrases: return "收好常用文字，减少重复输入。"
    case .clipboardAppearance: return "调整剪贴板面板的外观与展示方式。"
    case .input: return "找到适合你的滚动方向、速度与流畅度。"
    case .buttons: return "为鼠标按键分配更高效的操作。"
    case .launcher: return "整理常用应用，让下一次启动更直接。"
    case .launcherShortcuts: return "配置启动方式、快捷键与修饰键行为。"
    case .menuBarGeneral: return "收起不常用的图标，保持菜单栏清爽。"
    default: return "为更轻松的 Mac 日常而打造。"
    }
  }

  var body: some View {
    MTSettingsScaffold {
      VStack(alignment: .leading, spacing: 8) {
        Text("设置 / " + (SettingsPaneID(rawValue: identifier)?.group.title ?? "MacTool"))
          .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
        Text(title).font(.system(size: 28, weight: .bold, design: .rounded))
        Text(pageDescription).font(.system(size: 13)).foregroundStyle(.secondary)
      }
      .padding(.top, 8).padding(.bottom, 12)
      content
    }
    .navigationTitle(title)
    .accessibilityIdentifier("settings-page-\(identifier)")
  }
}

private struct AboutPage: View {
  var body: some View {
    Form {
      Section {
        LabeledContent("Version", value: appVersion)
        LabeledContent("Data & Privacy", value: "Local-first")
        LabeledContent("Keyboard Shortcuts", value: "Configured in each feature")
      }
    }
    .formStyle(.grouped)
  }

  private var appVersion: String {
    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
    return build.isEmpty ? version : "\(version) (\(build))"
  }
}
