//
// StatusMenuSettingsView.swift
// MacTool App · PluginPlatform（应用组装面，不引用业务 Controller）
//
// 宿主统一设置页的「状态栏菜单」页：逐插件定制状态栏菜单的
// - 折叠：全局默认 + 每插件覆盖（展开插件行可见「跟随全局默认」恢复入口）；
// - 展示：插件级与命令级两级开关，插件隐藏时其下命令开关一并禁用；
// - 顺序：行内上下移按钮调整顶级菜单中插件的先后（macOS 的 SwiftUI
//   List 无 onMove，故不用拖拽；命令在插件内仍按声明序）。
// 修改即时写入 StatusMenuCustomizationStore，下一次打开状态栏菜单即
// 生效；条目列表与状态栏菜单同源（同一快照分组口径），所见即所得。
// 本文件属 App 接线层，允许导入 SwiftUI/AppKit 与平台模块。
//

import PluginKernel
import PluginSDK
import PluginUI
import SwiftUI

/// 设置页中的一个插件菜单组（值快照：插件名 + 其全部菜单命令条目）。
private struct StatusMenuSettingsGroup: Identifiable {
    let pluginID: PluginID
    let displayName: String
    let entries: [PluginMenuEntry]

    var id: PluginID { pluginID }
}

/// 状态栏菜单自定义页（宿主统一设置页侧栏「宿主 → 状态栏菜单」呈现）。
struct StatusMenuSettingsView: View {
    /// 平台对象图（目录/宿主/管理存储的同一实例；与菜单构建同口径读快照）。
    let platform: ProductionPluginPlatform

    /// 自定义持久化缝隙（与 PluginMenuBuilder 共用同一 UserDefaults 键）。
    private let store = StatusMenuCustomizationStore()

    @State private var customization = StatusMenuCustomization()
    @State private var groups: [StatusMenuSettingsGroup] = []
    @State private var expandedPluginIDs: Set<PluginID> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text("状态栏菜单").font(.title2.bold())
                Text("自定义点击菜单栏图标时出现的插件菜单：每个插件可单独设置折叠与展示，用上下箭头调整插件顺序。修改后下一次打开菜单即生效。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Toggle("默认折叠多命令插件为子菜单", isOn: $customization.defaultCollapsed)
            Text("关闭后插件的菜单项将平铺显示在状态栏菜单中（单个插件可在下方覆盖此设置）。只有 1 个可见菜单项的插件始终平铺。")
                .font(.caption)
                .foregroundStyle(.secondary)
            if groups.isEmpty {
                Text("尚无插件贡献菜单。安装插件后，其菜单会出现在这里。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                List {
                    ForEach(Array(groups.enumerated()), id: \.element.pluginID) { index, group in
                        DisclosureGroup(isExpanded: expandedBinding(group.pluginID)) {
                            VStack(alignment: .leading, spacing: 8) {
                                Toggle(
                                    "在状态栏菜单中显示此插件",
                                    isOn: pluginVisibleBinding(group.pluginID)
                                )
                                HStack(spacing: 8) {
                                    Toggle(
                                        "折叠为子菜单",
                                        isOn: collapsedBinding(group.pluginID)
                                    )
                                    .disabled(!customization.isPluginVisible(group.pluginID))
                                    if customization.hasCollapsedOverride(group.pluginID) {
                                        Button("跟随全局默认") { clearCollapsedOverride(group.pluginID) }
                                            .controlSize(.small)
                                    }
                                }
                                Divider()
                                Text("菜单项")
                                    .font(.headline)
                                    .foregroundStyle(.secondary)
                                ForEach(group.entries, id: \.commandID) { entry in
                                    Toggle(
                                        entry.title,
                                        isOn: commandVisibleBinding(entry.commandID)
                                    )
                                    .disabled(!customization.isPluginVisible(group.pluginID))
                                }
                            }
                            .padding(.vertical, 4)
                        } label: {
                            HStack(spacing: 8) {
                                Text(group.displayName)
                                Text("\(visibleCount(in: group)) 个菜单")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if !customization.isPluginVisible(group.pluginID) {
                                    Text("已隐藏")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                reorderButtons(for: group, at: index)
                            }
                        }
                    }
                }
                HStack {
                    Text("展开可逐项设置展示与折叠；用上下箭头调整顺序。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("恢复默认设置") { reset() }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { await load() }
        .onChange(of: customization) { _, newValue in store.save(newValue) }
    }

    // MARK: - 数据加载

    /// 加载当前自定义并按「用户顺序 ∘ 快照原序」重建插件行（与菜单构建同口径）。
    /// 先等宿主 bootstrap 完成目录注册再枚举清单：本页随设置窗口在启动瞬间
    /// 打开时直接枚举会读到空目录、误报尚无插件贡献菜单。
    private func load() async {
        _ = await platform.host.bootstrap()
        customization = store.load()
        rebuildGroups()
    }

    /// 由菜单快照分组重建插件行：条目标题/归属与状态栏菜单同源，
    /// 展示顺序为 customization.pluginOrder 优先、快照原序兜底。
    private func rebuildGroups() {
        let enabled = (try? platform.managementStore.allRecords()).map {
            Set($0.filter(\.enabledIntent).map(\.pluginID))
        }
        let snapshot = PluginMenuSnapshotBuilder.build(
            manifests: platform.catalog.allManifests,
            reservedCommandIDs: [],
            activatedPluginIDs: Set(platform.host.activatedPluginIDs()),
            enabledPluginIDs: enabled,
            keyEquivalents: [:]
        )
        let snapshotGroups = PluginMenuBuilder.groupedEntries(in: snapshot)
        let entriesByPluginID = Dictionary(
            snapshotGroups.map { ($0.pluginID, $0.entries) }, uniquingKeysWith: { first, _ in first }
        )
        groups = customization.orderedPluginIDs(snapshotGroups.map(\.pluginID)).compactMap { pluginID in
            guard let entries = entriesByPluginID[pluginID] else { return nil }
            return StatusMenuSettingsGroup(
                pluginID: pluginID,
                displayName: platform.catalog.manifest(for: pluginID)?.name ?? pluginID.rawValue,
                entries: entries
            )
        }
    }

    /// 恢复默认：清掉全部自定义（折叠/隐藏/顺序），插件行回到快照原序。
    private func reset() {
        customization = StatusMenuCustomization()
        rebuildGroups()
    }

    /// 行内上下移按钮（首行禁上移、末行禁下移；macOS List 无 onMove）。
    @ViewBuilder private func reorderButtons(for group: StatusMenuSettingsGroup, at index: Int) -> some View {
        HStack(spacing: 2) {
            Button { movePlugin(group.pluginID, by: -1) } label: {
                Image(systemName: "chevron.up")
            }
            .buttonStyle(.borderless)
            .disabled(index == 0)
            .help("上移")
            .accessibilityLabel("将\(group.displayName)上移")
            Button { movePlugin(group.pluginID, by: 1) } label: {
                Image(systemName: "chevron.down")
            }
            .buttonStyle(.borderless)
            .disabled(index == groups.count - 1)
            .help("下移")
            .accessibilityLabel("将\(group.displayName)下移")
        }
    }

    /// 行序变化同步写入 pluginOrder（命令在组内顺序不变）；越界移动忽略。
    private func movePlugin(_ pluginID: PluginID, by offset: Int) {
        guard let index = groups.firstIndex(where: { $0.pluginID == pluginID }),
              groups.indices.contains(index + offset)
        else { return }
        groups.swapAt(index, index + offset)
        var updated = customization
        updated.setPluginOrder(groups.map(\.pluginID))
        customization = updated
    }

    private func clearCollapsedOverride(_ pluginID: PluginID) {
        var updated = customization
        updated.clearCollapsedOverride(pluginID: pluginID)
        customization = updated
    }

    private func visibleCount(in group: StatusMenuSettingsGroup) -> Int {
        guard customization.isPluginVisible(group.pluginID) else { return 0 }
        return group.entries.filter { customization.isCommandVisible($0.commandID) }.count
    }

    // MARK: - 绑定（复制-修改-回写 @State 的小桥；写触发 onChange 落盘）

    private func expandedBinding(_ pluginID: PluginID) -> Binding<Bool> {
        Binding(
            get: { expandedPluginIDs.contains(pluginID) },
            set: { expanded in
                if expanded { expandedPluginIDs.insert(pluginID) }
                else { expandedPluginIDs.remove(pluginID) }
            }
        )
    }

    private func pluginVisibleBinding(_ pluginID: PluginID) -> Binding<Bool> {
        Binding(
            get: { customization.isPluginVisible(pluginID) },
            set: { visible in
                var updated = customization
                updated.setPluginVisible(visible, pluginID: pluginID)
                customization = updated
            }
        )
    }

    private func collapsedBinding(_ pluginID: PluginID) -> Binding<Bool> {
        Binding(
            get: { customization.isCollapsed(pluginID) },
            set: { collapsed in
                var updated = customization
                updated.setCollapsed(collapsed, pluginID: pluginID)
                customization = updated
            }
        )
    }

    private func commandVisibleBinding(_ commandID: CommandID) -> Binding<Bool> {
        Binding(
            get: { customization.isCommandVisible(commandID) },
            set: { visible in
                var updated = customization
                updated.setCommandVisible(visible, commandID: commandID)
                customization = updated
            }
        )
    }
}
