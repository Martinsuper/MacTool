import AppKit
import SwiftUI

struct SettingsRootView: View {
  @Binding var selection: SettingsPaneID

  var body: some View {
    NavigationSplitView {
      VStack(alignment: .leading, spacing: 0) {
        HStack(spacing: 8) {
          MTBrandMark(size: 30)
          VStack(alignment: .leading, spacing: 3) {
            Text("MacTool").font(.system(size: 15, weight: .bold))
          }
        }
        .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 8)
        List(selection: Binding(
          get: { selection.sidebarPane },
          set: { selection = $0 }
        )) {
          Section {
              ForEach(SettingsPaneID.sidebarPanes) { pane in
                Label {
                  Text(pane.sidebarTitle).font(.system(size: 13, weight: selection.sidebarPane == pane ? .semibold : .regular))
                } icon: {
                  Image(systemName: pane.systemImage)
                    .foregroundStyle(selection.sidebarPane == pane ? Color.white : .secondary)
                    .frame(width: 22)
                }
                .padding(.vertical, 0)
                .tag(pane)
                .accessibilityIdentifier("settings-sidebar-\(pane.rawValue)")
              }
          }
        }
        .listStyle(.sidebar)
        .accessibilityIdentifier("settings-sidebar")
      }
      .navigationSplitViewColumnWidth(min: 180, ideal: 190, max: 220)
    } detail: {
      VStack(spacing: 0) {
        if !selection.tabs.isEmpty {
          HStack(spacing: 4) {
            ForEach(selection.tabs) { pane in
              Button {
                selection = pane
              } label: {
                Text(pane.title)
                  .lineLimit(1)
                  .font(.system(size: 12, weight: selection == pane ? .semibold : .regular))
                  .padding(.horizontal, 9).padding(.vertical, 6)
                  .background(selection == pane ? Color.accentColor.opacity(0.12) : .clear,
                              in: RoundedRectangle(cornerRadius: 8))
                  .foregroundStyle(selection == pane ? Color.accentColor : .secondary)
              }
              .buttonStyle(.plain)
              .accessibilityIdentifier("settings-tab-\(pane.rawValue)")
              .accessibilityAddTraits(selection == pane ? [.isSelected] : [])
            }
            Spacer(minLength: 0)
          }
          .padding(.horizontal, 16).padding(.vertical, 8)
          Divider()
        }
        VStack(spacing: 0) {
          if let feature = selection.feature {
            FeatureStatusView(id: feature, onOpenPermissions: { selection = .permissions })
              .id(feature.rawValue)
              .padding(.horizontal, 16).padding(.top, 8)
          }
          detail
        }
      }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
    .frame(
      minWidth: MTSettingsMetrics.sidebarWidth + MTSettingsMetrics.contentWidth,
      minHeight: MTSettingsMetrics.windowContentHeight
    )
    .accessibilityIdentifier("settings-root")
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      AppPermissions.shared.refresh()
    }
  }

  private func feature<T>(_ type: T.Type) -> T? {
    MacToolAppDelegate.shared?.features.compactMap { $0 as? T }.first
  }

  @ViewBuilder
  private var detail: some View {
    switch selection {
    case .appGeneral:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        AppOverviewView(onOpenPermissions: { selection = .permissions })
      }
    case .permissions:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        PermissionsSettingsView()
      }
    case .clipboardGeneral, .clipboardStorage, .clipboardRules, .clipboardPins, .clipboardQuickPhrases, .clipboardAppearance:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        if let controller = feature(ClipboardController.self) {
          ClipboardSettingsView(pane: selection, controller: controller)
        }
      }
    case .input:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        if let controller = feature(ScrollController.self) { ScrollingSettingsView(controller: controller) }
      }
    case .buttons:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        if let controller = feature(ScrollController.self) { ButtonsSettingsView(controller: controller) }
      }
    case .launcherShortcuts:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        if let controller = feature(LauncherController.self) { LauncherGeneralView(controller: controller) }
      }
    case .launcher:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        if let controller = feature(LauncherController.self) { LauncherAppListView(controller: controller) }
      }
    case .menuBarGeneral:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        if let controller = feature(MenuBarController.self) { MenuBarSettingsView(controller: controller) }
      }
    case .screenshotGeneral:
      SettingsPage(title: selection.title, identifier: selection.rawValue) {
        ScreenshotSettingsView()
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
    case .appGeneral: return "一个 MacTool，管理你的日常效率工具。"
    case .permissions: return "按需授权，所有功能共用一套系统权限。"
    case .clipboardGeneral: return "配置剪贴板的唤出、搜索和粘贴行为。"
    case .clipboardStorage: return "管理历史记录的容量、保留时间与数据。"
    case .clipboardRules: return "选择需要记录的内容，保护不想留下的信息。"
    case .clipboardPins: return "把常用内容固定下来，随时取用。"
    case .clipboardQuickPhrases: return "收好常用文字，减少重复输入。"
    case .clipboardAppearance: return "调整剪贴板面板的外观与展示方式。"
    case .input: return "找到适合你的滚动方向、速度与流畅度。"
    case .buttons: return "为鼠标按键分配更高效的操作。"
    case .launcher: return "整理常用应用，让下一次启动更直接。"
    case .launcherShortcuts: return "配置应用快捷键及临时停用方式。"
    case .menuBarGeneral: return "收起不常用的图标，保持菜单栏清爽。"
    case .screenshotGeneral: return "用快捷键截取屏幕区域或窗口，标注后可复制、保存或钉在桌面。"
    default: return "为更轻松的 Mac 日常而打造。"
    }
  }

  var body: some View {
    MTSettingsScaffold {
      VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.system(size: 20, weight: .semibold))
        Text(pageDescription).font(.system(size: 12)).foregroundStyle(.secondary)
      }
      .padding(.bottom, 2)
      content
    }
    .navigationTitle(title)
    .accessibilityIdentifier("settings-page-\(identifier)")
  }
}

private struct AboutPage: View {
  @State private var permissions = AppPermissions.shared
  @State private var copied = false
  @State private var copyReset: Task<Void, Never>?

  var body: some View {
    MTSettingsSection("MacTool") {
      LabeledContent("版本", value: appVersion)
      Divider()
      LabeledContent("数据与隐私", value: "历史在本地存储，云服务按操作发送内容")
      LabeledContent("快捷键", value: "在各功能页面中配置")
      if let releasesURL = URL(string: "https://github.com/Martinsuper/MacTool/releases") {
        Link("查看版本与下载…", destination: releasesURL)
      }
    }
    MTSettingsSection("诊断", footer: "诊断信息只包含版本、系统与权限状态，不包含剪贴板内容。反馈问题时附上它可更快定位。") {
      HStack(spacing: 10) {
        Button {
          copyDiagnostics()
        } label: {
          Label(copied ? "已复制到剪贴板" : "复制诊断信息",
                systemImage: copied ? "checkmark.circle.fill" : "doc.on.doc")
        }
        .accessibilityIdentifier("about-copy-diagnostics")
        Spacer(minLength: 0)
      }
    }
    .onAppear { permissions.refresh() }
  }

  private var appVersion: String {
    let build = DiagnosticsReport.currentBuild
    return build.isEmpty ? DiagnosticsReport.currentAppVersion
      : "\(DiagnosticsReport.currentAppVersion) (\(build))"
  }

  @MainActor
  private func copyDiagnostics() {
    permissions.refresh()
    let text = DiagnosticsReport.text(
      appVersion: DiagnosticsReport.currentAppVersion,
      build: DiagnosticsReport.currentBuild,
      macOSVersion: DiagnosticsReport.currentMacOSVersion,
      accessibility: permissions.accessibility,
      inputMonitoring: permissions.inputMonitoring,
      screenRecording: permissions.screenRecording,
      clipboardDatabaseBytes: ClipboardLibrary.persistentByteCount()
    )
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
    copied = true
    copyReset?.cancel()
    copyReset = Task {
      try? await Task.sleep(for: .seconds(2))
      guard !Task.isCancelled else { return }
      copied = false
    }
  }
}
