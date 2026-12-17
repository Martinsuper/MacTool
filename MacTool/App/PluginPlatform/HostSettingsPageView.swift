//
// HostSettingsPageView.swift
// MacTool App · PluginPlatform（应用组装面，不引用任何业务 Controller）
//
// 宿主统一设置页：聚合全部已启用插件的设置入口到一个窗口——
// - 清单声明了设置贡献（route/title/schema）的插件：详情区内嵌
//   声明式设置表单（DeclarativeSettingsFormView），经生产保存缝隙
//   读写宿主真实设置存储，无需拉起插件进程；
// - 仅声明了「<插件ID>.settings」命令的进程插件：详情区只提供
//   「打开插件设置页面」入口（点击经宿主命令转发到插件自身窗口，
//   进程插件的自定义界面无法嵌入宿主窗口），与插件管理页行内
//   设置按钮同口径（已激活或已启用意图时可调起）。
// - 侧栏首项为宿主固定页「状态栏菜单」：逐插件定制状态栏菜单的折叠、
//   展示与顺序（StatusMenuSettingsView），窗口默认停在该页。
// - 「插件管理」页内嵌原独立管理窗口的列表（PluginManagementPageView）：
//   安装/启停/更新/卸载；启用状态变化后切走即按最新启用集重载插件区段。
// 已停用（启用意图为假）的插件在侧栏沉入「已停用」分组：点开后
// 详情区只呈现启用引导（页头开关亦可直接启用），不进入表单/管理渲染；
// 重新启用后回到「插件」分组。分组与形态只按启用意图通用决定。
// 本文件属 App 接线层，允许导入 SwiftUI/AppKit 与平台模块。
//

import AppKit
import PluginKernel
import PluginSDK
import PluginUI
import SwiftUI

/// 统一设置页条目：清单中声明了设置贡献或设置命令的插件（纯值快照）。
/// 停用插件同样成条（侧栏沉入「已停用」分组、详情页头可直接启用），
/// 不再从设置页隐身——条目的排布与详情形态由宿主按启用意图通用决定。
private struct HostSettingsEntry: Identifiable {
    /// 插件 ID（选择标识）。
    let pluginID: PluginID
    /// 展示名（清单 name）。
    let displayName: String
    /// 设置贡献（可为空，与设置命令二选一或并存）。
    let contributions: [SettingsContribution]
    /// 设置命令 ID（清单声明了「<插件ID>.settings」时非 nil）。
    let settingsCommandID: CommandID?
    /// 打开主界面命令 ID（清单声明了「<插件ID>.open」时非 nil）。
    let openCommandID: CommandID?
    /// 打开主界面命令展示标题（取该命令的 title）。
    let openCommandTitle: String?
    /// 宿主管理命令 ID（清单声明了「<插件ID>.manage」时非 nil）。
    let managementCommandID: CommandID?
    /// 清单声明的全局热键列表。
    let hotkeys: [HotkeyContribution]
    /// 清单命令 ID → 展示标题（供快捷键等区域按命令呈现中文名）。
    let commandTitles: [CommandID: String]
    /// 清单版本文案（页头副题呈现；插件 ID 同排常显）。
    let versionDescription: String
    /// 启用意图（管理记录 enabledIntent；无记录为 false）。
    let isEnabledIntent: Bool

    var id: PluginID { pluginID }

    /// 页头「打开主界面」按钮是否展示：启动器主界面是浮动应用菜单，
    /// 设置页不再重复提供打开按钮（命令/菜单入口仍保留）。
    var showsHeaderOpenAction: Bool {
        pluginID.rawValue != "com.mactool.feature.launcher"
    }

    /// 侧栏/页头图标：内置功能插件按身份映射系统符号，其余用扩展符号兜底。
    static func symbolName(for pluginID: PluginID) -> String {
        switch pluginID.rawValue {
        case "com.mactool.feature.clipboard": "doc.on.clipboard"
        case "com.mactool.feature.screenshot": "camera.viewfinder"
        case "com.mactool.feature.launcher": "square.grid.2x2"
        case "com.mactool.feature.scroll": "scroll"
        case "com.mactool.feature.passvault": "lock.doc"
        case "com.mactool.ts.passvault": "lock.doc"
        case "com.folo.voiceinput": "mic"
        default: "puzzlepiece.extension"
        }
    }

    /// 由目录清单集合派生条目：声明了设置贡献/设置命令/管理命令的插件
    /// 全部成条并标记启用意图（侧栏按意图分组呈现），按展示名再插件 ID
    /// 确定性排序；无管理记录者按停用处理，与管理页条目映射同口径。
    static func entries(
        from manifests: [PluginManifest],
        enabledPluginIDs: Set<PluginID>
    ) -> [HostSettingsEntry] {
        manifests
            .compactMap { manifest in
                let commandID = manifest.contributions.commands
                    .first { $0.id.rawValue == manifest.id.rawValue + ".settings" }?.id
                let openCommand = manifest.contributions.commands
                    .first { $0.id.rawValue == manifest.id.rawValue + ".open" }
                let managementCommandID = manifest.contributions.commands
                    .first { $0.id.rawValue == manifest.id.rawValue + ".manage" }?.id
                guard !manifest.contributions.settings.isEmpty || commandID != nil
                        || managementCommandID != nil || openCommand != nil
                        || !manifest.contributions.hotkeys.isEmpty else { return nil }
                return HostSettingsEntry(
                    pluginID: manifest.id,
                    displayName: manifest.name,
                    contributions: manifest.contributions.settings,
                    settingsCommandID: commandID,
                    openCommandID: openCommand?.id,
                    openCommandTitle: openCommand?.title,
                    managementCommandID: managementCommandID,
                    hotkeys: manifest.contributions.hotkeys,
                    commandTitles: Dictionary(
                        uniqueKeysWithValues: manifest.contributions.commands.map { ($0.id, $0.title) }
                    ),
                    versionDescription: manifest.version.description,
                    isEnabledIntent: enabledPluginIDs.contains(manifest.id)
                )
            }
            .sorted {
                $0.displayName != $1.displayName
                    ? $0.displayName < $1.displayName
                    : $0.pluginID.rawValue < $1.pluginID.rawValue
            }
    }
}

/// 侧栏选择：宿主固定页（状态栏菜单自定义、插件管理、权限与系统）或某插件的设置页。
enum HostSettingsSelection: Hashable {
    case statusMenu
    case pluginManagement
    case permissions
    case mcpGateway
    case plugin(PluginID)
}

/// 侧栏选择模型（窗口常驻复用时由呈现入口改写）：状态栏菜单里声明式
/// 插件的「设置…」分流到本页对应 tab 时经此切换，无需换内容视图。
@MainActor
@Observable
final class HostSettingsSelectionModel {
    /// 默认停在「状态栏菜单」页；取消选择（nil）时详情区亦回退该页。
    var selection: HostSettingsSelection? = .statusMenu
}

/// 宿主统一设置页：侧栏含宿主固定页（状态栏菜单、插件管理、权限与系统）
/// 与插件列表，详情区呈现对应宿主页或选中插件的全部设置贡献表单
/// 与（若有）设置命令入口。
struct HostSettingsPageView: View {
    /// 平台对象图（目录/宿主/管理存储/保存缝隙工厂的同一实例）。
    let platform: ProductionPluginPlatform
    /// 侧栏选择模型（由窗口呈现入口持有并改写，支持常驻窗口内切 tab）。
    let selectionModel: HostSettingsSelectionModel

    @State private var entries: [HostSettingsEntry] = []
    @State private var isLoaded = false
    /// 侧栏搜索文本（按展示名/插件 ID 过滤两侧插件分组）。
    @State private var sidebarSearchText = ""
    /// 已激活插件集（侧栏「运行中」与页头状态片口径）。
    @State private var activatedPluginIDs: Set<PluginID> = []
    /// 页头启用开关切换中插件（防重复提交）。
    @State private var togglingPluginID: PluginID?
    /// 启停失败插件与类别化错误文案（详情区页头下方呈现，不静默失败）。
    @State private var toggleErrorPluginID: PluginID?
    @State private var toggleErrorMessage: String?

    private var selection: HostSettingsSelection? { selectionModel.selection }
    /// 可调起设置命令的插件集合（已激活 ∪ 启用意图，与管理页同口径）。
    @State private var commandAvailablePluginIDs: Set<PluginID> = []
    @State private var commandErrorPluginID: PluginID?
    @State private var commandErrorCategory: String?
    /// 插件管理页 Presenter（窗口生命周期内仅创建一次，与原独立管理窗口
    /// 同为常驻复用；数据在管理视图显形时重载）。
    @State private var managementPresenter: PluginManagementPagePresenter?

    /// 管理页条目签名（插件 ID + 启用意图 + 是否有设置入口）：停留在管理
    /// tab 时启停/安装/卸载也会实时改变它，触发侧边栏条目跟随重载——
    /// 否则停用后侧边栏仍显示该插件的设置入口，直到切 tab 或重开窗。
    private var managementPluginSignature: String {
        managementPresenter?.entries
            .map { "\($0.id.rawValue)\($0.enabledIntent ? 1 : 0)\($0.hasSettings ? 1 : 0)" }
            .joined(separator: ",") ?? ""
    }

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .frame(minWidth: 920, minHeight: 520)
        .task { await load() }
        // 窗口常驻复用、重开不换内容视图：显形时重载条目（补齐开窗后才登记的插件）。
        .onAppear { Task { await load() } }
        // 切 tab 时重载条目：在「插件管理」页内停用/启用插件后，切到该插件
        // 设置 tab 立即按最新启用集呈现（管理页启停不触发设置窗显形重载）。
        .onChange(of: selectionModel.selection) { _, _ in Task { await load() } }
        // 管理页条目变化（启停/安装/卸载）时立即重载：停留在管理 tab 时
        // 侧边栏也同步增减插件设置入口，无需切 tab 或重开窗。
        .onChange(of: managementPluginSignature) { _, _ in Task { await load() } }
    }

    /// 侧栏搜索过滤：展示名或插件 ID 命中（大小写不敏感）。
    private func sidebarMatches(_ entry: HostSettingsEntry) -> Bool {
        let query = sidebarSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return entry.displayName.localizedCaseInsensitiveContains(query)
            || entry.pluginID.rawValue.localizedCaseInsensitiveContains(query)
    }

    private var enabledSidebarEntries: [HostSettingsEntry] {
        entries.filter(\.isEnabledIntent).filter(sidebarMatches)
    }

    private var disabledSidebarEntries: [HostSettingsEntry] {
        entries.filter { !$0.isEnabledIntent }.filter(sidebarMatches)
    }

    /// 管理页条目中的更新可用性（侧栏角标；无管理条目为 false）。
    private func sidebarUpdateAvailable(_ entry: HostSettingsEntry) -> Bool {
        managementPresenter?.entries.first { $0.id == entry.pluginID }?.updateAvailable ?? false
    }

    /// 侧栏插件行：图标 + 名称 + 运行状态文字/角标（绿点仅作辅助）。
    @ViewBuilder
    private func sidebarPluginRow(_ entry: HostSettingsEntry) -> some View {
        HStack(spacing: 6) {
            Label(entry.displayName, systemImage: HostSettingsEntry.symbolName(for: entry.pluginID))
            Spacer(minLength: 4)
            if sidebarUpdateAvailable(entry) {
                SettingsDesignStatusBadge("有更新", tone: .info)
            }
            if activatedPluginIDs.contains(entry.pluginID) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(Color(nsColor: .systemGreen))
                        .frame(width: 6, height: 6)
                    Text("运行中")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else if entry.isEnabledIntent {
                Text("已启用")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Text("已停用")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("host-settings-row-\(entry.pluginID.rawValue)")
        .tag(HostSettingsSelection.plugin(entry.pluginID))
    }

    /// 侧栏：顶部搜索 + 宿主固定页 + 插件（已启用）+ 已停用分组
    /// （选中项决定详情区内容）。插件区段在条目加载完成前不出现。
    @ViewBuilder private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索插件", text: $sidebarSearchText)
                    .textFieldStyle(.plain)
                    .accessibilityLabel("搜索插件设置")
                    .accessibilityIdentifier("host-settings-search")
                if !sidebarSearchText.isEmpty {
                    Button {
                        sidebarSearchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.4), lineWidth: 0.5)
            }
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 4)
            List(selection: Binding(
                get: { selectionModel.selection },
                set: { selectionModel.selection = $0 }
            )) {
                Section("宿主") {
                    Label("状态栏菜单", systemImage: "menubar.rectangle")
                        .tag(HostSettingsSelection.statusMenu)
                    Label("插件管理", systemImage: "puzzlepiece.extension")
                        .tag(HostSettingsSelection.pluginManagement)
                    Label("权限与系统", systemImage: "lock.shield")
                        .tag(HostSettingsSelection.permissions)
                    Label("MCP 网关", systemImage: "network")
                        .tag(HostSettingsSelection.mcpGateway)
                }
                if !enabledSidebarEntries.isEmpty {
                    Section("插件") {
                        ForEach(enabledSidebarEntries) { entry in
                            sidebarPluginRow(entry)
                        }
                    }
                }
                if !disabledSidebarEntries.isEmpty {
                    Section("已停用") {
                        ForEach(disabledSidebarEntries) { entry in
                            sidebarPluginRow(entry)
                                .opacity(0.65)
                        }
                    }
                }
                if isLoaded, entries.isEmpty {
                    Section {
                        Text("尚无可设置的插件")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.sidebar)
        }
        .navigationSplitViewColumnWidth(min: 190, ideal: 220)
    }

    /// 详情区：选中宿主页时呈现其页面（状态栏菜单自定义/插件管理/权限与系统），
    /// 选中插件时呈现其设置贡献表单与设置命令入口；取消选择时回退宿主页。
    @ViewBuilder private var detail: some View {
        if case .plugin(let pluginID) = selection,
           let entry = entries.first(where: { $0.pluginID == pluginID }) {
            pluginDetail(entry: entry)
        } else if selection == .pluginManagement {
            if let managementPresenter {
                PluginManagementPageView(
                    presenter: managementPresenter,
                    onOpenPluginSettings: { pluginID in
                        selectionModel.selection = .plugin(pluginID)
                    },
                    onReloadExtensionHost: { pluginID in
                        try await platform.extensionHostComposition.reloadExtensionHostPlugin(pluginID: pluginID)
                    }
                )
            } else {
                SettingsDesignEmptyState(
                    symbol: "puzzlepiece.extension",
                    title: "正在加载…",
                    message: "正在准备插件管理。"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if selection == .permissions {
            HostPermissionsPageView(platform: platform)
        } else if selection == .mcpGateway {
            HostMCPGatewaySettingsView(platform: platform)
        } else if selection == nil || selection == .statusMenu {
            StatusMenuSettingsView(platform: platform)
        } else {
            SettingsDesignEmptyState(
                symbol: "gearshape",
                title: isLoaded ? "尚无插件提供设置入口" : "正在加载…",
                message: "安装插件后，其设置会出现在这里。"
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// 插件详情：页头固定（图标/名称/版本副题/启用状态片/打开设置直显按钮），
    /// 正文滚动区按共享分节卡片组织（声明式表单、管理区）。插件自有设置窗口
    /// 入口在页头直显（仅已激活或已启用意图时可调起，未启用时按钮禁用）。
    private func pluginDetail(entry: HostSettingsEntry) -> some View {
        let isAvailable = commandAvailablePluginIDs.contains(entry.pluginID)
        return VStack(alignment: .leading, spacing: 0) {
            pluginHeader(entry: entry, isAvailable: isAvailable)
                .padding(.horizontal, SettingsDesignMetrics.pagePadding)
                .padding(.top, SettingsDesignMetrics.pagePadding)
                .padding(.bottom, 8)
            if commandErrorPluginID == entry.pluginID, let category = commandErrorCategory {
                Label("打开失败（类别 \(category)）", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, SettingsDesignMetrics.pagePadding)
                    .padding(.bottom, 8)
            }
            if toggleErrorPluginID == entry.pluginID, let toggleErrorMessage {
                Label(toggleErrorMessage, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, SettingsDesignMetrics.pagePadding)
                    .padding(.bottom, 8)
            }
            Divider()
            ScrollView {
                detailColumns(entry: entry)
                    .padding(SettingsDesignMetrics.pagePadding)
                    // 拉宽窗口时正文不无限伸展（标签与控件间距随窗宽拉大）：
                    // 内容封顶 880pt 居中，页头仍保持全宽。
                    .frame(maxWidth: 880)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// 详情布局（单列模板，全部插件共用）：管理视图内部按「状态 → 表单 →
    /// 快捷键 → 操作 → 危险操作 → 列表」通用排序；无管理命令时表单单列呈现；
    /// 仅有自有设置命令的插件呈现引导卡。停用插件只呈现启用引导。
    @ViewBuilder
    private func detailColumns(entry: HostSettingsEntry) -> some View {
        let hasForm = !entry.contributions.isEmpty
        let hasManagement = entry.managementCommandID != nil
        if !entry.isEnabledIntent {
            disabledGuidance(entry: entry)
        } else {
            VStack(alignment: .leading, spacing: SettingsDesignMetrics.sectionSpacing) {
                if hasManagement {
                    managementColumn(entry: entry) {
                        if hasForm { formColumn(entry: entry) }
                    }
                } else if hasForm {
                    formColumn(entry: entry)
                }
                if !entry.hotkeys.isEmpty {
                    HostPluginHotkeysSectionView(
                        platform: platform,
                        pluginID: entry.pluginID,
                        hotkeys: entry.hotkeys,
                        commandTitles: entry.commandTitles
                    )
                    .id("hotkeys-\(entry.pluginID.rawValue)")
                }
                if !hasManagement && !hasForm
                    && (entry.settingsCommandID != nil || entry.openCommandID != nil) {
                    settingsOnlyGuidance(entry: entry)
                }
            }
        }
    }

    /// 停用引导：页头开关之外，正文给出明确的一步启用入口与原因说明。
    @ViewBuilder
    private func disabledGuidance(entry: HostSettingsEntry) -> some View {
        SettingsDesignSectionCard {
            SettingsDesignEmptyState(
                symbol: "power",
                title: "尚未启用",
                message: "启用并启动此插件后，即可在这里管理其设置、状态与列表。"
            ) {
                Button("启用此插件") { toggleEnabled(entry: entry, enabled: true) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(togglingPluginID == entry.pluginID)
            }
        }
    }

    /// 仅声明自有设置命令（无表单/管理描述）的插件：详情区给出直达入口
    /// 而非空白（此前此类条目详情为空）。
    @ViewBuilder
    private func settingsOnlyGuidance(entry: HostSettingsEntry) -> some View {
        let hasOpen = entry.openCommandID != nil
        SettingsDesignSectionCard {
            SettingsDesignEmptyState(
                symbol: HostSettingsEntry.symbolName(for: entry.pluginID),
                title: hasOpen ? "独立窗口界面" : "设置在插件自己的窗口中",
                message: hasOpen
                    ? "打开主界面即可使用全部功能，或直接前往插件设置。"
                    : "此插件未提供宿主内设置，打开其设置窗口即可配置。"
            ) {
                HStack(spacing: 8) {
                    if let openID = entry.openCommandID {
                        Button(entry.openCommandTitle ?? "打开") {
                            openSettingsCommand(entry: entry, commandID: openID)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    if let commandID = entry.settingsCommandID {
                        if hasOpen {
                            Button("打开插件设置…") {
                                openSettingsCommand(entry: entry, commandID: commandID)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        } else {
                            Button("打开插件设置…") {
                                openSettingsCommand(entry: entry, commandID: commandID)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    /// 表单列：各设置贡献一张分节卡（单列全宽，控件右对齐在详情宽度内弹性排布；
    /// 卡片与卡头保存栏由表单视图自行承载）。
    @ViewBuilder
    private func formColumn(entry: HostSettingsEntry) -> some View {
        VStack(alignment: .leading, spacing: SettingsDesignMetrics.sectionSpacing) {
            ForEach(entry.contributions, id: \.route) { contribution in
                HostSettingsFormSection(
                    platform: platform, pluginID: entry.pluginID,
                    contribution: contribution
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 插件管理区（单列模板的承载）：forms 为声明式表单列内容（无表单时空视图），
    /// 其余分区（状态/快捷键/操作/列表）由管理视图按描述符通用渲染。
    @ViewBuilder
    private func managementColumn<Forms: View>(
        entry: HostSettingsEntry,
        @ViewBuilder forms: @escaping () -> Forms
    ) -> some View {
        if let managementCommandID = entry.managementCommandID {
            HostPluginManagementView(
                platform: platform, pluginID: entry.pluginID,
                commandID: managementCommandID,
                isAvailable: commandAvailablePluginIDs.contains(entry.pluginID),
                opensSettingsCommandID: entry.settingsCommandID,
                forms: forms
            )
            // 按插件身份隔离状态：否则切 tab 时 @State 描述会残留上一个插件的。
            .id(entry.pluginID)
        }
    }

    /// 页头启用开关：与管理页同一 Presenter 状态双向同步（启用经首次激活
    /// 门禁、停用经生命周期路径），完成后按最新目录重载条目。
    private func toggleEnabled(entry: HostSettingsEntry, enabled: Bool) {
        guard let managementPresenter, togglingPluginID == nil else { return }
        togglingPluginID = entry.pluginID
        Task {
            // 条目陈旧/缺失先刷新 Presenter：否则 isAvailable 在空数组查无此项
            // 直接返回 false，启用静默失败（外部 CLI 安装同理无感知）。
            let cached = managementPresenter.entries
                .first(where: { $0.pluginID == entry.pluginID })
            if cached == nil || cached?.enabledIntent != entry.isEnabledIntent {
                await managementPresenter.load()
            }
            toggleErrorPluginID = nil
            toggleErrorMessage = nil
            let succeeded = enabled
                ? await managementPresenter.enable(pluginID: entry.pluginID)
                : await managementPresenter.disable(pluginID: entry.pluginID)
            if !succeeded {
                let category = managementPresenter.actionErrorCategory ?? .unknown
                toggleErrorPluginID = entry.pluginID
                toggleErrorMessage = "\(enabled ? "启用" : "停用")失败："
                    + "\(category.explanation)（\(category.rawValue)）"
            }
            togglingPluginID = nil
            await load()
        }
    }

    /// 固定页头：图标瓦片 + 名称 + 版本/插件 ID 副题；右侧状态徽标 +
    /// 启用开关（原地可操作）+ 自有设置主按钮（未启用时禁用）。
    private func pluginHeader(entry: HostSettingsEntry, isAvailable: Bool) -> some View {
        let statusText: String
        let statusTone: SettingsDesignStatusTone
        if activatedPluginIDs.contains(entry.pluginID) {
            statusText = "运行中"
            statusTone = .good
        } else if entry.isEnabledIntent {
            statusText = "已启用"
            statusTone = .good
        } else {
            statusText = "未启用"
            statusTone = .warn
        }
        return SettingsDesignPageHeader(
            symbol: HostSettingsEntry.symbolName(for: entry.pluginID),
            title: entry.displayName,
            subtitle: "版本 \(entry.versionDescription) · \(entry.pluginID.rawValue)"
        ) {
            HStack(spacing: 10) {
                SettingsDesignStatusBadge(statusText, tone: statusTone)
                Toggle(
                    "启用\(entry.displayName)",
                    isOn: Binding(
                        get: { entry.isEnabledIntent },
                        set: { toggleEnabled(entry: entry, enabled: $0) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityIdentifier("host-settings-enable-switch")
                .disabled(togglingPluginID == entry.pluginID)
                .help(entry.isEnabledIntent ? "停用此插件" : "启用此插件")
                if let openID = entry.openCommandID, entry.showsHeaderOpenAction {
                    Button(entry.openCommandTitle ?? "打开") {
                        openSettingsCommand(entry: entry, commandID: openID)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!isAvailable)
                    .help(isAvailable ? "打开插件主界面" : "先启用此插件")
                    if let commandID = entry.settingsCommandID {
                        Button("打开插件设置…") {
                            openSettingsCommand(entry: entry, commandID: commandID)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!isAvailable)
                        .help(isAvailable ? "打开插件自有设置窗口" : "先启用此插件")
                    }
                } else if let commandID = entry.settingsCommandID {
                    Button("打开插件设置…") {
                        openSettingsCommand(entry: entry, commandID: commandID)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!isAvailable)
                    .help(isAvailable ? "打开插件自有设置窗口" : "先启用并启动此插件")
                }
            }
            .padding(.top, 4)
        }
    }

    /// 加载条目与命令可用性（清单/激活集/启用意图均为只读副本）。
    /// 先等宿主 bootstrap 完成目录注册再枚举清单：页面可能在启动瞬间
    /// 经 --show-settings 打开，此时直接枚举会读到空目录而误报无可配置插件
    /// （与管理页 Handler 先 bootstrap 再取激活集同口径）。
    private func load() async {
        _ = await platform.host.bootstrap()
        let enabled = (try? platform.managementStore.allRecords())
            .map { Set($0.filter(\.enabledIntent).map(\.pluginID)) } ?? []
        // 条目按启用意图标记分组（已启用区/已停用区），无管理记录者按停用
        // 处理，与管理页条目映射（record?.enabledIntent ?? false）同口径。
        entries = HostSettingsEntry.entries(
            from: platform.catalog.allManifests,
            enabledPluginIDs: enabled
        )
        let activated = Set(await platform.host.activatedPluginIDs())
        activatedPluginIDs = activated
        commandAvailablePluginIDs = activated.union(enabled)
        // 选中插件若已从目录移除，回退宿主页，避免详情区停在空状态
        // （停用插件仍在目录中，不再回退，详情呈现启用引导）。
        await MainActor.run {
            if case .plugin(let pluginID) = selectionModel.selection,
               !entries.contains(where: { $0.pluginID == pluginID }) {
                selectionModel.selection = .statusMenu
            }
            // 管理页 Presenter 仅创建一次（与原独立窗口同为常驻复用）。
            if managementPresenter == nil {
                managementPresenter = PluginManagementPagePresenter(
                    handler: platform.makePluginManagementPageHandler()
                )
            }
        }
        // 条目为空先预加载：否则未访问「插件管理」tab 时页头开关的
        // enable/disable 在空数组中查无此项，静默失败。
        if let managementPresenter, managementPresenter.entries.isEmpty {
            await managementPresenter.load()
        }
        isLoaded = true
    }

    /// 调起插件设置命令：经宿主命令转发打开插件自身设置窗口。
    private func openSettingsCommand(entry: HostSettingsEntry, commandID: CommandID) {
        let host = platform.host
        Task {
            do {
                try await host.invokeCommand(commandID: commandID)
                commandErrorPluginID = nil
                commandErrorCategory = nil
            } catch {
                commandErrorPluginID = entry.pluginID
                commandErrorCategory = DeclarativeSettingsErrorCategory.token(for: error).rawValue
            }
        }
    }
}

/// 单项设置贡献表单区：经生产保存缝隙装配表单模型后内嵌呈现；
/// 装配失败只呈现不可用提示，不伪造可配置状态。
private struct HostSettingsFormSection: View {
    let platform: ProductionPluginPlatform
    let pluginID: PluginID
    let contribution: SettingsContribution

    @State private var form: DeclarativeSettingsFormModel?
    @State private var loadFailed = false

    var body: some View {
        Group {
            if let form {
                DeclarativeSettingsFormView(
                    form: form, embedded: true, sectionTitle: contribution.title
                )
            } else if loadFailed {
                SettingsDesignSectionCard(title: contribution.title) {
                    Label("设置表单不可用", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
            } else {
                SettingsDesignSectionCard(title: contribution.title) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在加载设置…").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .task { await load() }
    }

    /// 经平台工厂装配真实设置存储保存缝隙并构造表单模型（仅一次）。
    private func load() async {
        guard form == nil, !loadFailed else { return }
        do {
            let saver = try await platform.makeDeclarativeSettingsSaver(
                pluginID: pluginID, contribution: contribution
            )
            form = DeclarativeSettingsFormModel(contribution: contribution, saver: saver)
        } catch {
            loadFailed = true
        }
    }
}

/// 宿主统一设置页窗口静态呈现入口（供 AppDelegate 接线）。
@MainActor
enum HostSettingsPageWindow {
    /// 窗口常驻复用（进程生命周期内至多一个）：关闭不释放、重开不换
    /// 内容视图（关窗释放与重开换视图均曾引发段错误，症状为关窗即
    /// 整应用退出）；条目与可用性在视图 onAppear 时按最新目录重载。
    private static var retainedWindow: NSWindow?
    /// 选择模型常驻持有（与窗口同生命周期，供菜单分流时跨窗口改写选择）。
    private static var retainedSelectionModel: HostSettingsSelectionModel?

    /// 呈现设置页窗口；已有窗口仅激活前置，不重复创建。
    /// selectedPluginID 非 nil 时切换到该插件 tab（菜单「设置…」声明式分流用）；
    /// selection 非 nil 时切换到指定宿主页 tab（如「插件管理…」入口）。
    static func present(
        platform: ProductionPluginPlatform,
        selectedPluginID: PluginID? = nil,
        selection: HostSettingsSelection? = nil
    ) {
        let targetSelection = selectedPluginID.map { HostSettingsSelection.plugin($0) } ?? selection
        if let window = retainedWindow {
            if let targetSelection {
                retainedSelectionModel?.selection = targetSelection
            }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let selectionModel = HostSettingsSelectionModel()
        if let targetSelection { selectionModel.selection = targetSelection }
        retainedSelectionModel = selectionModel
        let hostingView = NSHostingView(
            rootView: HostSettingsPageView(platform: platform, selectionModel: selectionModel)
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "设置"
        window.setFrameAutosaveName("MacTool.HostSettingsWindow")
        window.contentView = hostingView
        window.center()
        window.isReleasedWhenClosed = false
        retainedWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - UI 测试缝（仅 --ui-test-open-host-settings 触发）

    /// 以临时目录平台 + 合成清单/管理记录呈现统一设置页，供 UI 自动化验收：
    /// 全部持久化在临时目录，bootstrap 无启用包可定位（不激活任何进程），
    /// 清单手工注册后由页内 load 按启用意图分组。
    static func presentUITestFixture() {
        do {
            let baseDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("mactool-ui-host-settings-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
            guard let platform = ProductionPluginPlatform.makeIfAvailable(baseDirectory: baseDirectory) else {
                NSLog("MacTool UI test host-settings fixture: platform unavailable")
                return
            }
            let clipboardLike = try uiTestManifest(
                id: "com.mactool.uitest.clipboard", name: "测试剪贴板",
                withContribution: true, withSettingsCommand: false
            )
            let disabled = try uiTestManifest(
                id: "com.mactool.uitest.old", name: "测试旧插件",
                withContribution: true, withSettingsCommand: false
            )
            let commandOnly = try uiTestManifest(
                id: "com.mactool.uitest.commandonly", name: "测试命令插件",
                withContribution: false, withSettingsCommand: true
            )
            for manifest in [clipboardLike, disabled, commandOnly] {
                try platform.catalog.register(manifest)
            }
            try seedUITestRecord(platform: platform, manifest: clipboardLike, enabled: true)
            try seedUITestRecord(platform: platform, manifest: disabled, enabled: false)
            try seedUITestRecord(platform: platform, manifest: commandOnly, enabled: true)
            // 测试缝临时以常规应用策略呈现：accessory 策略下窗口无法可靠前置/获焦，
            // UI 自动化点击会被其它应用窗口遮挡。
            NSApp.setActivationPolicy(.regular)
            present(platform: platform)
            // 浮动层级保证测试桌面上其它窗口不遮挡自动化点击（仅测试缝路径）。
            retainedWindow?.level = .floating
            retainedWindow?.orderFrontRegardless()
            retainedWindow?.makeKeyAndOrderFront(nil)
        } catch {
            NSLog("MacTool UI test host-settings fixture failed: %@", String(describing: error))
        }
    }

    private static func seedUITestRecord(
        platform: ProductionPluginPlatform, manifest: PluginManifest, enabled: Bool
    ) throws {
        let record = try ManagedPluginRecord(
            pluginID: manifest.id,
            activeVersion: try SemanticVersion(parsing: "1.0.0"),
            enabledIntent: enabled,
            grantedCapabilities: Set(manifest.capabilities.map(\.id)),
            configurationMetadata: .object([:]),
            updatedAtMilliseconds: 0
        )
        _ = try platform.managementStore.upsert(record)
    }

    /// 合成清单：与内置插件同构的最小合法形态（仅供测试缝验收数据面）。
    private static func uiTestManifest(
        id: String, name: String, withContribution: Bool, withSettingsCommand: Bool
    ) throws -> PluginManifest {
        let schema: JSONValue = .object(["type": .string("object")])
        var commands: [JSONValue] = [
            .object([
                "id": .string(id + ".open"), "title": .string("打开"),
                "inputSchema": schema, "outputSchema": schema, "effect": .string("localMutation")
            ])
        ]
        if withSettingsCommand {
            commands.append(.object([
                "id": .string(id + ".settings"), "title": .string("测试插件设置…"),
                "inputSchema": schema, "outputSchema": schema, "effect": .string("localMutation")
            ]))
        }
        var settings: [JSONValue] = []
        if withContribution {
            settings = [.object([
                "route": .string(id + ".general"),
                "title": .string("通用设置"),
                "schema": .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "x-fieldOrder": .array(["pauseRecording", "checkInterval"].map(JSONValue.string)),
                    "properties": .object([
                        "pauseRecording": .object([
                            "type": .string("boolean"), "title": .string("暂停记录剪贴板"),
                            "description": .string("开启后不再记录新的剪贴板内容。"),
                            "x-group": .string("记录"), "default": .bool(false)
                        ]),
                        "checkInterval": .object([
                            "type": .string("number"), "title": .string("空闲检查间隔（秒）"),
                            "minimum": .number(try JSONNumber(0.1)),
                            "maximum": .number(try JSONNumber(10.0)),
                            "x-group": .string("记录"), "x-widget": .string("slider"),
                            "default": .number(try JSONNumber(0.15))
                        ])
                    ])
                ])
            ])]
        }
        return try PluginManifest(json: .object([
            "manifestVersion": .number(.int(1)),
            "id": .string(id), "name": .string(name), "version": .string("1.0.0"),
            "hostAPI": .string(">=1.0.0 <2.0.0"),
            "execution": .object([
                "mode": .string("process"), "protocolVersion": .number(.int(1)),
                "entrypoints": .object(["macos-arm64": .string("TestPlugin.app/Contents/MacOS/TestPlugin")])
            ]),
            "platform": .object(["os": .string("macos"), "minimumVersion": .string("14.0")]),
            "activation": .array([.string("onStartup")]),
            "capabilities": .array([
                .object(["id": .string("clipboard.read"), "purpose": .string("测试能力")])
            ]),
            "contributions": .object([
                "commands": .array(commands),
                "menus": .array([
                    .object(["location": .string("native-uitest"), "command": .string(id + ".open")])
                ]),
                "settings": .array(settings)
            ])
        ]))
    }
}
