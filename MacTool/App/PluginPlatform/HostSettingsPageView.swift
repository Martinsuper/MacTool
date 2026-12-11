//
// HostSettingsPageView.swift
// MacTool App · PluginPlatform（应用组装面，不引用任何业务 Controller）
//
// 宿主统一设置页：聚合全部已登记插件的设置入口到一个窗口——
// - 清单声明了设置贡献（route/title/schema）的插件：详情区内嵌
//   声明式设置表单（DeclarativeSettingsFormView），经生产保存缝隙
//   读写宿主真实设置存储，无需拉起插件进程，停用期间同样可编辑；
// - 仅声明了「<插件ID>.settings」命令的进程插件：详情区只提供
//   「打开插件设置页面」入口（点击经宿主命令转发到插件自身窗口，
//   进程插件的自定义界面无法嵌入宿主窗口）。未启用/未激活时禁用，
//   与插件管理页行内设置按钮同口径。
// - 侧栏首项为宿主固定页「状态栏菜单」：逐插件定制状态栏菜单的折叠、
//   展示与顺序（StatusMenuSettingsView），窗口默认停在该页。
// 本文件属 App 接线层，允许导入 SwiftUI/AppKit 与平台模块。
//

import AppKit
import PluginKernel
import PluginSDK
import PluginUI
import SwiftUI

/// 统一设置页条目：清单中声明了设置贡献或设置命令的插件（纯值快照）。
private struct HostSettingsEntry: Identifiable {
    /// 插件 ID（选择标识）。
    let pluginID: PluginID
    /// 展示名（清单 name）。
    let displayName: String
    /// 设置贡献（可为空，与设置命令二选一或并存）。
    let contributions: [SettingsContribution]
    /// 设置命令 ID（清单声明了「<插件ID>.settings」时非 nil）。
    let settingsCommandID: CommandID?
    /// 宿主管理命令 ID（清单声明了「<插件ID>.manage」时非 nil）。
    let managementCommandID: CommandID?
    /// 清单版本文案（页头副题呈现；调试用插件 ID 仅作次级信息）。
    let versionDescription: String

    var id: PluginID { pluginID }

    /// 侧栏/页头图标：内置功能插件按身份映射系统符号，其余用扩展符号兜底。
    static func symbolName(for pluginID: PluginID) -> String {
        switch pluginID.rawValue {
        case "com.mactool.feature.clipboard": "doc.on.clipboard"
        case "com.mactool.feature.screenshot": "camera.viewfinder"
        case "com.mactool.feature.launcher": "square.grid.2x2"
        case "com.mactool.feature.scroll": "scroll"
        case "com.mactool.feature.passvault": "lock.doc"
        case "com.folo.voiceinput": "mic"
        default: "puzzlepiece.extension"
        }
    }

    /// 由目录清单集合派生条目：按展示名再插件 ID 确定性排序。
    static func entries(from manifests: [PluginManifest]) -> [HostSettingsEntry] {
        manifests
            .compactMap { manifest in
                let commandID = manifest.contributions.commands
                    .first { $0.id.rawValue == manifest.id.rawValue + ".settings" }?.id
                let managementCommandID = manifest.contributions.commands
                    .first { $0.id.rawValue == manifest.id.rawValue + ".manage" }?.id
                guard !manifest.contributions.settings.isEmpty || commandID != nil
                        || managementCommandID != nil else { return nil }
                return HostSettingsEntry(
                    pluginID: manifest.id,
                    displayName: manifest.name,
                    contributions: manifest.contributions.settings,
                    settingsCommandID: commandID,
                    managementCommandID: managementCommandID,
                    versionDescription: manifest.version.description
                )
            }
            .sorted {
                $0.displayName != $1.displayName
                    ? $0.displayName < $1.displayName
                    : $0.pluginID.rawValue < $1.pluginID.rawValue
            }
    }
}

/// 侧栏选择：宿主固定页（状态栏菜单自定义、权限与系统）或某插件的设置页。
enum HostSettingsSelection: Hashable {
    case statusMenu
    case permissions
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

/// 宿主统一设置页：侧栏含宿主固定页「状态栏菜单」与插件列表，
/// 详情区呈现状态栏菜单自定义（StatusMenuSettingsView）或选中插件的
/// 全部设置贡献表单与（若有）设置命令入口。
struct HostSettingsPageView: View {
    /// 平台对象图（目录/宿主/管理存储/保存缝隙工厂的同一实例）。
    let platform: ProductionPluginPlatform
    /// 侧栏选择模型（由窗口呈现入口持有并改写，支持常驻窗口内切 tab）。
    let selectionModel: HostSettingsSelectionModel

    @State private var entries: [HostSettingsEntry] = []
    @State private var isLoaded = false

    private var selection: HostSettingsSelection? { selectionModel.selection }
    /// 可调起设置命令的插件集合（已激活 ∪ 启用意图，与管理页同口径）。
    @State private var commandAvailablePluginIDs: Set<PluginID> = []
    @State private var commandErrorPluginID: PluginID?
    @State private var commandErrorCategory: String?

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .frame(minWidth: 720, minHeight: 480)
        .task { await load() }
        // 窗口常驻复用、重开不换内容视图：显形时重载条目（补齐开窗后才登记的插件）。
        .onAppear { Task { await load() } }
    }

    /// 侧栏：宿主固定页「状态栏菜单」+ 插件列表（选中项决定详情区内容）。
    /// 插件区段在条目加载完成前不出现；无插件时仅宿主页一行。
    @ViewBuilder private var sidebar: some View {
        List(selection: Binding(
            get: { selectionModel.selection },
            set: { selectionModel.selection = $0 }
        )) {
            Section("宿主") {
                Label("状态栏菜单", systemImage: "menubar.rectangle")
                    .tag(HostSettingsSelection.statusMenu)
                Label("权限与系统", systemImage: "lock.shield")
                    .tag(HostSettingsSelection.permissions)
            }
            if !entries.isEmpty {
                Section("插件") {
                    ForEach(entries) { entry in
                        HStack(spacing: 6) {
                            Label(entry.displayName, systemImage: HostSettingsEntry.symbolName(for: entry.pluginID))
                            Spacer(minLength: 4)
                            if commandAvailablePluginIDs.contains(entry.pluginID) {
                                Circle()
                                    .fill(Color(nsColor: .systemGreen))
                                    .frame(width: 6, height: 6)
                                    .help("已启用")
                            }
                        }
                        .tag(HostSettingsSelection.plugin(entry.pluginID))
                    }
                }
            }
        }
        .navigationSplitViewColumnWidth(min: 180, ideal: 220)
    }

    /// 详情区：选中宿主页时呈现状态栏菜单自定义，选中插件时呈现其
    /// 设置贡献表单与设置命令入口；取消选择时回退宿主页。
    @ViewBuilder private var detail: some View {
        if case .plugin(let pluginID) = selection,
           let entry = entries.first(where: { $0.pluginID == pluginID }) {
            pluginDetail(entry: entry)
        } else if selection == .permissions {
            HostPermissionsPageView()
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

    /// 插件详情：页头固定（图标/名称/版本副题/启用状态片/溢出菜单），正文滚动区
    /// 按共享分节卡片组织（声明式表单、管理区）。「打开插件设置页面」收进页头
    /// 溢出菜单（仅已激活或已启用意图时可调起），不再占正文底部一块。
    private func pluginDetail(entry: HostSettingsEntry) -> some View {
        let isAvailable = commandAvailablePluginIDs.contains(entry.pluginID)
        return VStack(alignment: .leading, spacing: 0) {
            pluginHeader(entry: entry, isAvailable: isAvailable)
                .padding(.horizontal, SettingsDesignMetrics.pagePadding)
                .padding(.top, SettingsDesignMetrics.pagePadding)
                .padding(.bottom, 12)
            if entry.settingsCommandID != nil, !isAvailable {
                Text("先在插件管理中启用并启动此插件，即可打开其设置页面。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, SettingsDesignMetrics.pagePadding)
                    .padding(.bottom, 8)
            }
            if commandErrorPluginID == entry.pluginID, let category = commandErrorCategory {
                Label("打开失败（类别 \(category)）", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, SettingsDesignMetrics.pagePadding)
                    .padding(.bottom, 8)
            }
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: SettingsDesignMetrics.sectionSpacing) {
                        ForEach(entry.contributions, id: \.route) { contribution in
                            SettingsDesignSectionCard(title: contribution.title) {
                                HostSettingsFormSection(
                                    platform: platform, pluginID: entry.pluginID,
                                    contribution: contribution
                                )
                            }
                        }
                        if let managementCommandID = entry.managementCommandID {
                            HostPluginManagementView(
                                platform: platform, pluginID: entry.pluginID,
                                commandID: managementCommandID,
                                isAvailable: isAvailable,
                                scrollProxy: proxy
                            )
                            // 按插件身份隔离状态：否则切 tab 时 @State 描述会残留上一个插件的。
                            .id(entry.pluginID)
                        }
                    }
                    .padding(SettingsDesignMetrics.pagePadding)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// 固定页头：图标瓦片 + 名称 + 版本/ID 副题；右侧启用状态片与溢出菜单
    /// （打开插件设置页面 / 在插件管理页中打开）。
    private func pluginHeader(entry: HostSettingsEntry, isAvailable: Bool) -> some View {
        SettingsDesignPageHeader(
            symbol: HostSettingsEntry.symbolName(for: entry.pluginID),
            title: entry.displayName,
            subtitle: "版本 \(entry.versionDescription) · \(entry.pluginID.rawValue)"
        ) {
            HStack(spacing: 8) {
                Label(
                    isAvailable ? "已启用" : "未启用",
                    systemImage: isAvailable ? "checkmark.circle.fill" : "circle"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(isAvailable ? Color(nsColor: .systemGreen) : Color.secondary)
                Menu {
                    if let commandID = entry.settingsCommandID {
                        Button("打开插件设置页面") {
                            openSettingsCommand(entry: entry, commandID: commandID)
                        }
                        .disabled(!isAvailable)
                    }
                    Button("在插件管理页中打开…") {
                        PluginManagementPageWindow.present(platform: platform)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .help("更多操作")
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
        entries = HostSettingsEntry.entries(from: platform.catalog.allManifests)
        let enabled = (try? platform.managementStore.allRecords())
            .map { Set($0.filter(\.enabledIntent).map(\.pluginID)) } ?? []
        commandAvailablePluginIDs = Set(platform.host.activatedPluginIDs()).union(enabled)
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
                DeclarativeSettingsFormView(form: form, embedded: true)
            } else if loadFailed {
                Label("设置表单不可用", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在加载设置…").foregroundStyle(.secondary)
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
    /// selectedPluginID 非 nil 时切换到该插件 tab（菜单「设置…」声明式分流用）。
    static func present(platform: ProductionPluginPlatform, selectedPluginID: PluginID? = nil) {
        if let window = retainedWindow {
            if let selectedPluginID {
                retainedSelectionModel?.selection = .plugin(selectedPluginID)
            }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let selectionModel = HostSettingsSelectionModel()
        if let selectedPluginID { selectionModel.selection = .plugin(selectedPluginID) }
        retainedSelectionModel = selectionModel
        let hostingView = NSHostingView(
            rootView: HostSettingsPageView(platform: platform, selectionModel: selectionModel)
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 600),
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
}
