import SwiftUI

/// 统一设置窗口的 SwiftUI 根视图。
///
/// 用 `NavigationSplitView`(左侧按功能分组的侧栏 + 右侧详情)取代原先 sindresorhus
/// `Settings` 包的工具栏标签页。窗口尺寸恒定,每个页面内部自行滚动,切换标签时
/// **窗口零跳动**——这是用户最初痛点(忽大忽小、风格割裂)的根治点。
///
/// 迁移期间:剪贴板已是 SwiftUI,直接渲染;滚动/启动器/菜单栏的旧 AppKit VC 经
/// `AppKitPaneRepresentable` 包装渲染。后续阶段逐个把后三者替换为原生 SwiftUI,
/// 本文件的 `paneContent(for:)` 分支随之收敛。
struct SettingsRootView: View {
  @Binding var selection: SettingsPaneID

  var body: some View {
    NavigationSplitView {
      List(selection: $selection) {
        ForEach(SettingsPaneID.Group.allCases) { group in
          Section(group.title) {
            ForEach(panes(in: group)) { pane in
              Label(pane.title, systemImage: pane.systemImage)
                .tag(pane)
            }
          }
        }
      }
      .navigationSplitViewColumnWidth(MTSettingsMetrics.sidebarWidth)
      .listStyle(.sidebar)
    } detail: {
      paneContent(for: selection)
        .frame(
          minWidth: MTSettingsMetrics.contentWidth + MTSettingsMetrics.contentPadding * 2,
          maxWidth: .infinity,
          maxHeight: .infinity
        )
        .navigationTitle(selection.title)
    }
    .frame(
      width: MTSettingsMetrics.sidebarWidth + MTSettingsMetrics.contentWidth
        + MTSettingsMetrics.contentPadding * 2,
      height: MTSettingsMetrics.windowContentHeight
    )
  }

  private func panes(in group: SettingsPaneID.Group) -> [SettingsPaneID] {
    SettingsPaneID.allCases.filter { $0.group == group }
  }

  /// 各页面的内容。SwiftUI 页面直接渲染;旧 AppKit 页面经桥接渲染。
  @ViewBuilder
  private func paneContent(for pane: SettingsPaneID) -> some View {
    switch pane {
    // 剪贴板 —— 已是 SwiftUI
    case .general:
      GeneralSettingsPane()
    case .appearance:
      AppearanceSettingsPane()
    case .storage:
      StorageSettingsPane()
    case .pins:
      PinsSettingsPane()
        .environment(AppState.shared)
        .modelContainer(Storage.shared.container)
    case .ignore:
      IgnoreSettingsPane()
    case .advanced:
      AdvancedSettingsPane()

    // 滚动—— 已迁移为原生 SwiftUI
    case .scrollScrolling:
      ScrollingSettingsView()
    case .scrollButtons:
      ButtonsSettingsView()

    // 启动器—— 已迁移为原生 SwiftUI
    case .launcherApps:
      LauncherAppListView()
    case .launcherGeneral:
      LauncherGeneralView()

    // 菜单栏—— 已迁移为原生 SwiftUI
    case .menuBarGeneral:
      MenuBarSettingsView()
    }
  }
}
