//
// StatusMenuSettingsView.swift
// MacTool App · PluginPlatform（应用组装面，不引用业务 Controller）
//
// 宿主统一设置页的「状态栏菜单」页：逐插件定制状态栏菜单的
// - 折叠：全局默认 + 每插件覆盖（展开插件行可见「跟随全局默认」恢复入口）；
// - 展示：插件级与命令级两级开关，插件隐藏时其下命令开关一并禁用；
// - 顺序：拖拽排序（macOS 的 SwiftUI List 无 onMove，故用原生
//   draggable/dropDestination 自行实现）——拖插件行调整顶级菜单中
//   插件的先后，展开后拖菜单项调整其在组内的顺序；落点按目标行
//   上/下半区决定插入到目标之前/之后，目标行高亮提示当前落点行。
// 修改即时写入 StatusMenuCustomizationStore，下一次打开状态栏菜单即
// 生效；条目列表与状态栏菜单同源（同一快照分组口径），所见即所得。
// 本文件属 App 接线层，允许导入 SwiftUI/AppKit 与平台模块。
//

import PluginKernel
import PluginSDK
import PluginUI
import SwiftUI

/// 设置页中的一个插件菜单组（值快照：插件名 + 其全部菜单命令条目，
/// entries 按当前用户命令顺序排列，拖拽时就地重排）。
private struct StatusMenuSettingsGroup: Identifiable {
    let pluginID: PluginID
    let displayName: String
    var entries: [PluginMenuEntry]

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
    /// 拖拽落点行高测量（判定落点在行上半区还是下半区）与当前高亮行。
    @State private var pluginRowHeights: [PluginID: CGFloat] = [:]
    @State private var commandRowHeights: [CommandID: CGFloat] = [:]
    @State private var dropTargetPluginID: PluginID?
    @State private var dropTargetCommandID: CommandID?
    /// 标题槽所选插件的 manage 状态行（nil=加载中；[] = 无状态行/拉取失败）。
    @State private var titleSlotRows: [PluginManagementStatusItem]?

    var body: some View {
        // 整页走 ScrollView（与权限页/插件详情页同构）：详情区内嵌 List 时，List 按
        // DisclosureGroup 展开内容测得的最小高度（约 1956pt）会撑爆 NavigationSplitView
        // 详情列，列内容被居中裁剪到窗口外、整窗显示空白。故插件行改以 VStack +
        // DisclosureGroup 组织，拖拽仍走手写的 draggable/dropDestination 实现。
        // 布局：左设置列 + 右实时预览（宽屏并排、窄屏上下堆叠，ViewThatFits 择一）。
        ScrollView {
            VStack(alignment: .leading, spacing: SettingsDesignMetrics.sectionSpacing) {
                SettingsDesignPageHeader(
                    symbol: "menubar.rectangle",
                    title: "状态栏菜单",
                    subtitle: "拖拽调整顺序，展开逐项设置展示与折叠；修改后下一次打开菜单即生效。"
                ) {
                    Button("恢复默认设置") { reset() }
                        .controlSize(.small)
                        .disabled(groups.isEmpty)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 16) {
                        settingsColumns
                        previewPanel
                            .frame(width: 270, alignment: .topLeading)
                    }
                    VStack(alignment: .leading, spacing: SettingsDesignMetrics.sectionSpacing) {
                        settingsColumns
                        previewPanel
                    }
                }
            }
            .padding(SettingsDesignMetrics.pagePadding)
            .frame(maxWidth: 880, alignment: .topLeading)
        }
        .task { load() }
        // 窗口常驻复用、重开不换内容视图：显形时重建分组（补齐开窗后才登记的插件）。
        .onAppear { load() }
        .onChange(of: customization) { _, newValue in store.save(newValue) }
        // 标题槽所选插件变化时拉其 manage 状态行供第二选择器（空 ID 时任务直接清行）。
        .task(id: customization.titleSlotPluginID ?? "") { await loadTitleSlotRows() }
    }

    /// 左侧设置列：常规 → 菜单栏标题显示 → 插件菜单列表。
    @ViewBuilder
    private var settingsColumns: some View {
        VStack(alignment: .leading, spacing: SettingsDesignMetrics.sectionSpacing) {
            SettingsDesignSectionCard(title: "常规") {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("在菜单栏显示 MacTool 图标")
                        Text("关闭后菜单栏图标隐藏，重启保持关闭；重新开启立即显示。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Toggle("", isOn: statusItemVisibleBinding())
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("默认折叠多命令插件为子菜单")
                        Text("关闭后插件的菜单项将平铺显示在状态栏菜单中（单个插件可在下方覆盖此设置）。只有 1 个可见菜单项的插件始终平铺。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Toggle("", isOn: $customization.defaultCollapsed)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
            }
            SettingsDesignSectionCard(title: "菜单栏标题显示") {
                Picker("在菜单栏图标旁显示", selection: titleSlotPluginBinding()) {
                    Text("不显示").tag("")
                    ForEach(groups) { group in
                        Text(group.displayName).tag(group.pluginID.rawValue)
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: 260, alignment: .leading)
                if customization.titleSlotPluginID != nil {
                    if let titleSlotRows, !titleSlotRows.isEmpty {
                        Picker("显示的状态行", selection: titleSlotStatusKeyBinding()) {
                            ForEach(titleSlotRows) { row in
                                Text("\(row.label)：\(row.value)").tag(row.key)
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(maxWidth: 360, alignment: .leading)
                    } else {
                        Text(titleSlotRows == nil ? "正在加载该插件的状态…" : "该插件暂无可显示的状态行（需先启用并启动，或该插件未提供状态）。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Picker("呈现样式", selection: titleSlotStyleBinding()) {
                        ForEach(TitleSlotStyle.allCases, id: \.self) { style in
                            Text(style.displayName).tag(style.rawValue)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(maxWidth: 260, alignment: .leading)
                    Text("圆环比例取状态行数值（无数值行回退默认图标），变化时圆环扫过动画；标题文本每 30 秒刷新一次，插件停用时自动清空。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("选择一个插件后，其一行状态（如 AI 额度）会常驻显示在菜单栏图标旁。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if groups.isEmpty {
                Text("尚无插件贡献菜单。安装插件后，其菜单会出现在这里。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(groups) { group in
                        pluginRow(group)
                    }
                }
                Text("拖拽插件行调整顺序；展开可逐项设置展示与折叠、拖拽菜单项调整组内顺序。恢复默认设置在页头。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - 实时预览（与状态栏菜单同源快照构建，所见即所得）

    private var previewSelectedRow: PluginManagementStatusItem? {
        guard let rows = titleSlotRows, !rows.isEmpty else { return nil }
        if let key = customization.titleSlotStatusKey,
           let matched = rows.first(where: { $0.key == key }) {
            return matched
        }
        return rows.first
    }

    @ViewBuilder
    private func previewRing(fraction: Double?) -> some View {
        ZStack {
            Circle()
                .stroke(Color.secondary.opacity(0.35), lineWidth: 2.5)
            if let fraction, fraction > 0 {
                Circle()
                    .trim(from: 0, to: min(fraction, 1))
                    .stroke(Color(nsColor: .systemGreen), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
        }
        .frame(width: 18, height: 18)
    }

    @ViewBuilder
    private var previewPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsDesignSectionLabel("实时预览")
            VStack(alignment: .leading, spacing: 0) {
                // 模拟菜单栏条：图标/标题槽按当前配置呈现。
                HStack(spacing: 7) {
                    if !customization.showsStatusItem {
                        Text("MacTool 图标已隐藏")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        previewStatusItem
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "ellipsis")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                Divider()
                // 模拟下拉菜单：分组/折叠/隐藏与真实菜单同口径。
                VStack(alignment: .leading, spacing: 3) {
                    if groups.isEmpty {
                        Text("尚无插件贡献菜单")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 4)
                    }
                    ForEach(Array(groups.enumerated()), id: \.element.pluginID) { groupIndex, group in
                        if groupIndex > 0 { Divider().opacity(0.6) }
                        previewGroup(group)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 7)
            }
            .background(
                Color(nsColor: .controlBackgroundColor).opacity(0.9),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 0.5)
            }
            Text("预览与状态栏菜单同源构建：顺序、折叠、隐藏、标题槽样式即时反映。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var previewStatusItem: some View {
        let style = customization.titleSlotStyleValue
        Group {
            if customization.titleSlotPluginID == nil {
                appIconPlaceholder
            } else {
                switch style {
                case .textOnly:
                    Text(previewSelectedRow?.value ?? "状态")
                        .font(.caption.weight(.medium))
                case .ringOnly:
                    previewRing(fraction: previewSelectedRow?.fraction)
                case .ringWithText:
                    HStack(spacing: 6) {
                        previewRing(fraction: previewSelectedRow?.fraction)
                        Text(previewSelectedRow?.value ?? "状态")
                            .font(.caption.weight(.medium))
                    }
                case .multiRingWithText, .multiRingWithPercents:
                    multiRingPreview(style: style)
                }
            }
        }
    }

    private var appIconPlaceholder: some View {
        RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(Color.accentColor)
            .frame(width: 18, height: 18)
            .overlay {
                Text("M")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
            }
    }

    @ViewBuilder
    private func multiRingPreview(style: TitleSlotStyle) -> some View {
        let rows = (titleSlotRows ?? []).filter { $0.fraction != nil || $0.fractions != nil }
        HStack(spacing: 7) {
            ForEach(Array(rows.prefix(3).enumerated()), id: \.offset) { _, row in
                HStack(spacing: 3) {
                    previewRing(fraction: row.fraction ?? row.fractions?.filter { $0 >= 0 }.min())
                    if style == .multiRingWithPercents, let fraction = row.fraction {
                        Text("\(Int((fraction * 100).rounded()))%")
                            .font(.caption2.weight(.medium))
                    }
                }
            }
            if rows.isEmpty {
                previewRing(fraction: nil)
            } else if style == .multiRingWithText {
                Text(previewSelectedRow?.value ?? "状态")
                    .font(.caption.weight(.medium))
            }
        }
    }

    @ViewBuilder
    private func previewGroup(_ group: StatusMenuSettingsGroup) -> some View {
        let visibleEntries = group.entries.filter { customization.isCommandVisible($0.commandID) }
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(group.displayName)
                    .font(.caption.weight(.semibold))
                if !customization.isPluginVisible(group.pluginID) {
                    SettingsDesignStatusBadge("已隐藏", tone: .neutral)
                } else if visibleEntries.isEmpty {
                    SettingsDesignStatusBadge("无可见菜单", tone: .neutral)
                } else if customization.isCollapsed(group.pluginID), visibleEntries.count > 1 {
                    Text("▸ 子菜单")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            if customization.isPluginVisible(group.pluginID) {
                ForEach(Array(visibleEntries.enumerated()), id: \.element.commandID) { _, entry in
                    HStack(spacing: 6) {
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text(entry.title)
                            .font(.caption)
                            .lineLimit(1)
                    }
                    .padding(.leading, 10)
                }
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - 插件行（拖拽排序 + 展开编辑）

    /// 折叠模式（逐插件三态）：跟随全局 / 始终折叠 / 始终平铺。
    /// 与既有覆盖存储同口径：跟随全局 = 无覆盖；折叠/平铺 = 覆盖值。
    private enum CollapseMode: Hashable {
        case follow, fold, flat
    }

    private func collapseMode(for pluginID: PluginID) -> CollapseMode {
        guard customization.hasCollapsedOverride(pluginID) else { return .follow }
        return customization.isCollapsed(pluginID) ? .fold : .flat
    }

    private func collapseModeLabel(for pluginID: PluginID) -> String {
        switch collapseMode(for: pluginID) {
        case .follow: "跟随全局"
        case .fold: "折叠"
        case .flat: "平铺"
        }
    }

    private func collapseModeBinding(_ pluginID: PluginID) -> Binding<CollapseMode> {
        Binding(
            get: { collapseMode(for: pluginID) },
            set: { mode in
                var updated = customization
                switch mode {
                case .follow:
                    updated.clearCollapsedOverride(pluginID: pluginID)
                case .fold:
                    updated.setCollapsed(true, pluginID: pluginID)
                case .flat:
                    updated.setCollapsed(false, pluginID: pluginID)
                }
                customization = updated
            }
        )
    }

    /// 插件行：收起态即可见显示开关与折叠模式标签；展开后为折叠方式
    /// 分段 + 逐菜单项行。整行包成分节卡，与页面其它分区同外观。
    private func pluginRow(_ group: StatusMenuSettingsGroup) -> some View {
        SettingsDesignSectionCard {
            DisclosureGroup(isExpanded: expandedBinding(group.pluginID)) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Text("折叠方式")
                            .font(.callout)
                        Picker("", selection: collapseModeBinding(group.pluginID)) {
                            Text("跟随全局").tag(CollapseMode.follow)
                            Text("始终折叠").tag(CollapseMode.fold)
                            Text("始终平铺").tag(CollapseMode.flat)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 300, alignment: .leading)
                        .disabled(!customization.isPluginVisible(group.pluginID))
                    }
                    Divider()
                    Text("菜单项")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                    ForEach(group.entries, id: \.commandID) { entry in
                        commandRow(entry, in: group)
                    }
                }
                .padding(.vertical, 4)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "line.3.horizontal")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help("拖拽调整插件顺序")
                        .accessibilityLabel("拖拽手柄")
                    Text(group.displayName)
                    Text("\(visibleCount(in: group)) 个菜单")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !customization.isPluginVisible(group.pluginID) {
                        Text("已隐藏")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(collapseModeLabel(for: group.pluginID))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Toggle(
                        "显示\(group.displayName)",
                        isOn: pluginVisibleBinding(group.pluginID)
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .help("在状态栏菜单中显示此插件")
                }
                .draggable(group.pluginID.rawValue)
            }
        }
        .background(dropTargetPluginID == group.pluginID ? Color.accentColor.opacity(0.12) : Color.clear)
        .overlay { measuredHeight { pluginRowHeights[group.pluginID] = $0 } }
        .dropDestination(for: String.self, action: { items, location in
            dropPlugin(items, targetPluginID: group.pluginID, locationY: location.y)
        }, isTargeted: { targeted in setPluginTarget(targeted, pluginID: group.pluginID) })
    }

    /// 组内菜单项行：手柄拖拽调整组内顺序（Toggle 点击不受拖拽影响）。
    private func commandRow(_ entry: PluginMenuEntry, in group: StatusMenuSettingsGroup) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal")
                .font(.caption)
                .foregroundStyle(.secondary)
                .help("拖拽调整菜单顺序")
                .accessibilityLabel("拖拽手柄")
            Toggle(entry.title, isOn: commandVisibleBinding(entry.commandID))
                .disabled(!customization.isPluginVisible(group.pluginID))
        }
        .draggable(entry.commandID.rawValue)
        .background(dropTargetCommandID == entry.commandID ? Color.accentColor.opacity(0.12) : Color.clear)
        .overlay { measuredHeight { commandRowHeights[entry.commandID] = $0 } }
        .dropDestination(for: String.self, action: { items, location in
            dropCommand(items, targetCommandID: entry.commandID, pluginID: group.pluginID, locationY: location.y)
        }, isTargeted: { targeted in setCommandTarget(targeted, commandID: entry.commandID) })
    }

    /// 行高测量覆盖层（供落点上下半区判定；onAppear/onChange 时回写避免更新期写状态）。
    @ViewBuilder private func measuredHeight(_ record: @escaping (CGFloat) -> Void) -> some View {
        GeometryReader { proxy in
            Color.clear
                .onAppear { record(proxy.size.height) }
                .onChange(of: proxy.size.height) { _, newHeight in record(newHeight) }
        }
        .allowsHitTesting(false)
    }

    // MARK: - 数据加载

    /// 加载当前自定义并按「用户顺序 ∘ 快照原序」重建插件行（与菜单构建同口径）。
    private func load() {
        customization = store.load()
        rebuildGroups()
    }

    /// 由菜单快照分组重建插件行：条目标题/归属与状态栏菜单同源，
    /// 插件顺序与组内命令顺序均为用户顺序优先、快照原序兜底。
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
            guard let storedEntries = entriesByPluginID[pluginID] else { return nil }
            let byCommandID = Dictionary(
                storedEntries.map { ($0.commandID, $0) }, uniquingKeysWith: { first, _ in first }
            )
            let orderedEntries = customization
                .orderedCommandIDs(storedEntries.map(\.commandID), pluginID: pluginID)
                .compactMap { byCommandID[$0] }
            return StatusMenuSettingsGroup(
                pluginID: pluginID,
                displayName: platform.catalog.manifest(for: pluginID)?.name ?? pluginID.rawValue,
                entries: orderedEntries
            )
        }
    }

    /// 恢复默认：清掉全部自定义（折叠/隐藏/插件与组内顺序），回到快照原序。
    private func reset() {
        customization = StatusMenuCustomization()
        rebuildGroups()
        notifyTitleSlotChanged()
    }

    // MARK: - 菜单栏标题槽

    /// 标题槽插件选择绑定（空串=不显示）：写入后立即落盘并通知委托重启刷新，
    /// 不等 onChange 的保存（避免委托读到旧配置）。
    private func titleSlotPluginBinding() -> Binding<String> {
        Binding(
            get: { customization.titleSlotPluginID ?? "" },
            set: { newValue in
                customization.titleSlotPluginID = newValue.isEmpty ? nil : newValue
                if newValue.isEmpty { customization.titleSlotStatusKey = nil }
                notifyTitleSlotChanged()
            }
        )
    }

    /// 标题槽状态行绑定（空串=取首行）：同上即时落盘并通知。
    private func titleSlotStatusKeyBinding() -> Binding<String> {
        Binding(
            get: { customization.titleSlotStatusKey ?? titleSlotRows?.first?.key ?? "" },
            set: { newValue in
                customization.titleSlotStatusKey = newValue.isEmpty ? nil : newValue
                notifyTitleSlotChanged()
            }
        )
    }

    /// 呈现样式绑定（仅文字/仅圆环/圆环+文字）：即时落盘并通知委托重绘。
    private func titleSlotStyleBinding() -> Binding<String> {
        Binding(
            get: { customization.titleSlotStyleValue.rawValue },
            set: { newValue in
                customization.titleSlotStyle = newValue
                notifyTitleSlotChanged()
            }
        )
    }

    private func notifyTitleSlotChanged() {
        store.save(customization)
        NotificationCenter.default.post(name: .macToolStatusBarTitleConfigChanged, object: nil)
    }

    /// 拉所选插件的 manage 状态行供第二选择器（经其清单 manage 命令 describe）。
    private func loadTitleSlotRows() async {
        guard let rawID = customization.titleSlotPluginID,
              let pluginID = try? PluginID(rawID) else {
            titleSlotRows = []
            return
        }
        guard let commandID = platform.catalog.manifest(for: pluginID)?.contributions.commands
            .first(where: { $0.id.rawValue == pluginID.rawValue + ".manage" })?.id else {
            titleSlotRows = []
            return
        }
        do {
            let output = try await platform.host.invokeCommand(
                commandID: commandID,
                input: PluginManagementRequest.describe().jsonValue,
                options: CallOptions(requestedTotalBudgetMs: 10_000)
            )
            titleSlotRows = PluginManagementDescriptor(json: output).status
        } catch {
            titleSlotRows = []
        }
    }

    private func visibleCount(in group: StatusMenuSettingsGroup) -> Int {
        guard customization.isPluginVisible(group.pluginID) else { return 0 }
        return group.entries.filter { customization.isCommandVisible($0.commandID) }.count
    }

    // MARK: - 拖拽落盘（落点行上半区插到目标前、下半区插到目标后）

    private func dropPlugin(_ items: [String], targetPluginID: PluginID, locationY: CGFloat) -> Bool {
        guard let raw = items.first, let draggedID = try? PluginID(raw), draggedID != targetPluginID,
              let from = groups.firstIndex(where: { $0.pluginID == draggedID }),
              let targetIndex = groups.firstIndex(where: { $0.pluginID == targetPluginID })
        else { return false }
        let halfHeight = (pluginRowHeights[targetPluginID] ?? 32) / 2
        var insertionIndex = locationY < halfHeight ? targetIndex : targetIndex + 1
        var reordered = groups
        let moved = reordered.remove(at: from)
        if from < insertionIndex { insertionIndex -= 1 }
        reordered.insert(moved, at: insertionIndex)
        groups = reordered

        var updated = customization
        updated.setPluginOrder(reordered.map(\.pluginID))
        customization = updated
        return true
    }

    private func dropCommand(
        _ items: [String], targetCommandID: CommandID, pluginID: PluginID, locationY: CGFloat
    ) -> Bool {
        guard let raw = items.first, let draggedID = try? CommandID(raw), draggedID != targetCommandID,
              let groupIndex = groups.firstIndex(where: { $0.pluginID == pluginID })
        else { return false }
        var reordered = groups
        var entries = reordered[groupIndex].entries
        guard let from = entries.firstIndex(where: { $0.commandID == draggedID }),
              let targetIndex = entries.firstIndex(where: { $0.commandID == targetCommandID })
        else { return false }
        let halfHeight = (commandRowHeights[targetCommandID] ?? 24) / 2
        var insertionIndex = locationY < halfHeight ? targetIndex : targetIndex + 1
        let moved = entries.remove(at: from)
        if from < insertionIndex { insertionIndex -= 1 }
        entries.insert(moved, at: insertionIndex)
        reordered[groupIndex].entries = entries
        groups = reordered

        var updated = customization
        updated.setCommandOrder(entries.map(\.commandID), pluginID: pluginID)
        customization = updated
        return true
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

    /// 落点高亮进出：离开某行时仅当高亮仍属于它才清，避免离开旧行晚于进入新行时误删高亮。
    private func setPluginTarget(_ targeted: Bool, pluginID: PluginID) {
        if targeted { dropTargetPluginID = pluginID }
        else if dropTargetPluginID == pluginID { dropTargetPluginID = nil }
    }

    private func setCommandTarget(_ targeted: Bool, commandID: CommandID) {
        if targeted { dropTargetCommandID = commandID }
        else if dropTargetCommandID == commandID { dropTargetCommandID = nil }
    }

    /// 菜单栏图标开关：写 customization（onChange 落盘）并实时应用到状态项。
    private func statusItemVisibleBinding() -> Binding<Bool> {
        Binding(
            get: { customization.showsStatusItem },
            set: { visible in
                var updated = customization
                updated.showStatusItem = visible
                customization = updated
                MacToolAppDelegate.shared?.setStatusItemVisible(visible)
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
