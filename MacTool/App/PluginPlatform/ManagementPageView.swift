import AppKit
import ApplicationServices
import CoreGraphics
import PluginSDK
import PluginUI
import SwiftUI
import UniformTypeIdentifiers

/// 插件管理页（宿主统一设置页「插件管理」tab）：安装/启停/更新/卸载。
/// 与设置窗其它页共用页头与卡片形态；行内「设置」优先直达宿主设置页
/// 对应插件 tab（无宿主页入口时回退插件自有设置命令）。能力→系统权限
/// 徽标由声明能力与当前 TCC 状态通用推导，不按插件区分。
struct PluginManagementPageView: View {
    @State private var presenter: PluginManagementPagePresenter
    @State private var searchText = ""
    @State private var selectedPlugin: PluginManagementEntry?
    @State private var isDropTargeted = false
    @State private var showErrorDetails = false
    /// 状态筛选（全部/运行中/已安装/有更新），与搜索叠加过滤。
    @State private var filterMode: FilterMode = .all
    @State private var screenRecordingGranted = CGPreflightScreenCaptureAccess()
    @State private var accessibilityGranted = AXIsProcessTrusted()
    /// 直达宿主设置页插件 tab 的回调（由统一设置页注入；nil 时行内设置走自有窗口）。
    var onOpenPluginSettings: ((PluginID) -> Void)?
    /// Extension Host 插件热重载回调（开发用；nil 时不显示热重载入口）。
    var onReloadExtensionHost: (@MainActor (PluginID) async throws -> Void)?
    /// 热重载结果反馈（页面消息区展示简洁结果）。
    @State private var reloadFeedback: String?

    private enum FilterMode: String, CaseIterable {
        case all, running, installed, updates

        var title: String {
            switch self {
            case .all: "全部"
            case .running: "运行中"
            case .installed: "已安装"
            case .updates: "有更新"
            }
        }

        func matches(_ entry: PluginManagementEntry) -> Bool {
            switch self {
            case .all: true
            case .running: entry.isActivated
            case .installed: entry.hasManagementRecord
            case .updates: entry.updateAvailable
            }
        }
    }

    init(
        presenter: PluginManagementPagePresenter,
        onOpenPluginSettings: ((PluginID) -> Void)? = nil,
        onReloadExtensionHost: (@MainActor (PluginID) async throws -> Void)? = nil
    ) {
        _presenter = State(initialValue: presenter)
        // 切 tab 回访时视图重建：搜索框初值取 Presenter 检索文本，避免列表
        // 按旧检索过滤而输入框为空的错位（onChange 持续回写保持双向一致）。
        _searchText = State(initialValue: presenter.searchText)
        self.onOpenPluginSettings = onOpenPluginSettings
        self.onReloadExtensionHost = onReloadExtensionHost
    }

    private var installedCount: Int {
        presenter.entries.filter(\.hasManagementRecord).count
    }

    private var runningCount: Int {
        presenter.entries.filter(\.isActivated).count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsDesignPageHeader(
                symbol: "puzzlepiece.extension",
                title: "插件管理",
                subtitle: "\(installedCount) 个已安装 · \(runningCount) 个运行中。拖入 ZIP 或文件夹即可安装。"
            ) {
                HStack(spacing: 8) {
                    Button {
                        run { await presenter.installPlaceholder() }
                    } label: {
                        Label("安装插件…", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .keyboardShortcut("o", modifiers: .command)
                    Button { run { await presenter.refresh(); return true } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("刷新插件与运行状态")
                    .accessibilityLabel("刷新插件列表")
                }
                .disabled(presenter.isActionInFlight)
            }
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("搜索插件", text: $searchText)
                        .textFieldStyle(.plain)
                        .accessibilityLabel("搜索已安装插件")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .frame(maxWidth: 260, alignment: .leading)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.4), lineWidth: 0.5)
                }
                Picker("", selection: $filterMode) {
                    ForEach(FilterMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 320, alignment: .leading)
                .accessibilityLabel("按状态筛选插件")
                Spacer(minLength: 4)
                Text("⌘O 安装")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .disabled(presenter.isActionInFlight)
            if presenter.isActionInFlight {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(progressText).font(.callout).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            if let category = presenter.actionErrorCategory {
                VStack(alignment: .leading, spacing: 6) {
                    Label(category.explanation, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    HStack {
                        Button("重试") { Task { await presenter.retry() } }
                        Button(showErrorDetails ? "收起详情" : "查看详情") { showErrorDetails.toggle() }
                    }
                    if showErrorDetails { Text("诊断代码：" + category.rawValue).font(.caption).textSelection(.enabled) }
                }
                .font(.callout)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                .disabled(presenter.isActionInFlight)
            } else if let notice = presenter.notice {
                Label(notice, systemImage: "checkmark.circle").font(.callout).foregroundStyle(.secondary)
            }
            if let reloadFeedback {
                Label(reloadFeedback, systemImage: "arrow.clockwise.circle")
                    .font(.callout).foregroundStyle(.secondary)
            }
            content
            dropzoneFooter
        }
        .padding(SettingsDesignMetrics.pagePadding)
        // 内嵌设置页详情列呈现：尺寸由详情区驱动，不再自带窗口最小尺寸。
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: SettingsDesignMetrics.cardRadius)
                    .stroke(.tint, style: StrokeStyle(lineWidth: 2, dash: [8]))
                    .padding(6).allowsHitTesting(false)
            }
        }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $isDropTargeted, perform: acceptDrop)
        .task { await presenter.load() }
        // 窗口常驻复用、重开不换内容视图：显形时重载数据，避免陈旧列表。
        .onAppear {
            screenRecordingGranted = CGPreflightScreenCaptureAccess()
            accessibilityGranted = AXIsProcessTrusted()
            run { await presenter.load(); return true }
        }
        .onChange(of: searchText) { _, value in presenter.searchText = value }
        .sheet(item: $selectedPlugin) { snapshot in
            detail(for: presenter.entries.first { $0.id == snapshot.id } ?? snapshot)
        }
        .alert("清除插件数据？", isPresented: Binding(
            get: { presenter.pendingPurgeConfirmation != nil }, set: { _ in }
        )) {
            Button("取消", role: .cancel) { presenter.cancelPurgeConfirmation() }
            Button("清除并卸载", role: .destructive) { run { await presenter.confirmPurgeUninstall() } }
        } message: {
            Text("将卸载此插件并清除其本地数据、设置和凭据，此操作不可撤销。")
        }
    }

    /// 常驻拖放安装区（除整页拖放外给出显式入口提示）。
    private var dropzoneFooter: some View {
        HStack(spacing: 8) {
            Image(systemName: "shippingbox")
            Text("拖入插件 ZIP 或文件夹即可安装")
            Spacer()
            Text("\(runningCount) 个运行中 · \(installedCount) 个已安装")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, SettingsDesignMetrics.cardPaddingHorizontal)
        .padding(.vertical, SettingsDesignMetrics.cardPaddingVertical)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(nsColor: .controlBackgroundColor).opacity(0.6),
            in: RoundedRectangle(cornerRadius: SettingsDesignMetrics.cardRadius, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: SettingsDesignMetrics.cardRadius, style: .continuous)
                .stroke(Color(nsColor: .separatorColor).opacity(0.5), style: StrokeStyle(lineWidth: 0.7, dash: [5, 4]))
        }
    }

    @ViewBuilder private var content: some View {
        if case .loading = presenter.state {
            emptyState(title: "正在读取插件…", subtitle: "请稍候", symbol: "puzzlepiece.extension")
        } else if case .failed(let category) = presenter.state {
            SettingsDesignEmptyState(
                symbol: "exclamationmark.triangle",
                title: "无法读取插件列表",
                message: category.explanation
            ) {
                Button("重试") { run { await presenter.load(); return true } }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if presenter.entries.isEmpty {
            SettingsDesignEmptyState(
                symbol: "puzzlepiece.extension",
                title: "按需安装你的工具",
                message: "MacTool 本体只负责管理插件。点击“安装插件”或拖入 ZIP 文件开始。"
            ) {
                Button("安装插件…") { run { await presenter.installPlaceholder() } }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if visibleEntries.isEmpty {
            SettingsDesignEmptyState(
                symbol: "magnifyingglass",
                title: "没有找到匹配的插件",
                message: filterMode == .all ? "换个名称或插件 ID 试试。" : "该筛选下暂无插件。"
            ) {
                Button("清除搜索与筛选") {
                    searchText = ""
                    filterMode = .all
                }
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(visibleEntries) { entry in
                        row(for: entry)
                        if entry.id != visibleEntries.last?.id { Divider().padding(.leading, 56) }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
            }
            .background(
                Color(nsColor: .controlBackgroundColor),
                in: RoundedRectangle(cornerRadius: SettingsDesignMetrics.cardRadius, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: SettingsDesignMetrics.cardRadius, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.4), lineWidth: 0.5)
            }
        }
    }

    private var visibleEntries: [PluginManagementEntry] {
        presenter.sections.flatMap(\.entries).filter { filterMode.matches($0) }
    }

    private func emptyState(title: String, subtitle: String, symbol: String) -> some View {
        SettingsDesignEmptyState(symbol: symbol, title: title, message: subtitle)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 能力→系统权限通用推导：声明 screen.capture 且屏幕录制未授予、
    /// 声明 input.listen/input.post 且辅助功能未信任时给出提示徽标。
    private func permissionHint(for entry: PluginManagementEntry) -> String? {
        let capabilities = Set(entry.declaredCapabilities.map(\.rawValue))
        if capabilities.contains("screen.capture"), !screenRecordingGranted {
            return "需屏幕录制"
        }
        if capabilities.contains("input.listen") || capabilities.contains("input.post"), !accessibilityGranted {
            return "需辅助功能"
        }
        return nil
    }

    private func row(for entry: PluginManagementEntry) -> some View {
        let canOpenHostTab = entry.hasHostSettings && onOpenPluginSettings != nil
        let canOpenOwnSettings = entry.hasSettings && entry.isActivated
        return HStack(spacing: 12) {
            Image(systemName: entry.symbol).font(.title2)
                .foregroundStyle(entry.enabledIntent ? Color.accentColor : Color.secondary)
                .frame(width: 36, height: 40).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(entry.displayName).font(.headline)
                    SettingsDesignStatusBadge(status(for: entry))
                    if entry.isExtensionHost { SettingsDesignStatusBadge("TS", tone: .info) }
                    if !entry.mcpToolNames.isEmpty {
                        SettingsDesignStatusBadge("MCP \(entry.mcpToolNames.count)", tone: .neutral)
                    }
                    if entry.updateAvailable { SettingsDesignStatusBadge("有更新", tone: .info) }
                    if let hint = permissionHint(for: entry) {
                        SettingsDesignStatusBadge(hint, tone: .warn)
                    }
                }
                Text(entry.summary.isEmpty ? "独立安装的功能插件" : entry.summary)
                    .font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
            // 已停用行弱化呈现（位置固定不跳位，靠状态文字与此弱化区分）。
            .opacity(entry.enabledIntent ? 1 : 0.6)
            Spacer(minLength: 8)
            if presenter.currentAction?.pluginID == entry.id { ProgressView().controlSize(.small) }
            if presenter.isAvailable(.activate(entry.id)) {
                Button(presenter.failedPluginID == entry.id ? "重试启动" : "启动") { run { await presenter.activate(pluginID: entry.id) } }
            }
            if entry.hasHostSettings || entry.hasSettings {
                Button("设置") {
                    if canOpenHostTab, let onOpenPluginSettings {
                        onOpenPluginSettings(entry.id)
                    } else {
                        run { await presenter.openSettings(pluginID: entry.id) }
                    }
                }
                .disabled(!(canOpenHostTab || canOpenOwnSettings))
                .help(canOpenHostTab ? "打开此插件的设置页" : (entry.isActivated ? "打开插件设置" : "先启用并启动插件，即可打开其自有设置窗口"))
            }
            if entry.hasManagementRecord {
                Toggle("启用“\(entry.displayName)”", isOn: Binding(
                    get: { entry.enabledIntent }, set: { enabled in
                        run { enabled ? await presenter.enable(pluginID: entry.id) : await presenter.disable(pluginID: entry.id) }
                    }
                ))
                .labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
            Menu {
                Button("插件详情…") { selectedPlugin = entry }
                if entry.isExtensionHost && entry.isActivated && onReloadExtensionHost != nil {
                    Button("热重载（开发）") {
                        guard let onReloadExtensionHost else { return }
                        Task { @MainActor in
                            do {
                                try await onReloadExtensionHost(entry.id)
                                reloadFeedback = "已热重载 \(entry.displayName)"
                            } catch {
                                reloadFeedback = "热重载失败：\(PluginManagementErrorCategory.token(for: error).rawValue)"
                            }
                        }
                    }
                }
                if entry.updateAvailable { Button("更新插件") { run { await presenter.update(pluginID: entry.id) } } }
                if presenter.isAvailable(.restoreRetainedData(entry.id)) {
                    Button("恢复保留数据") { run { await presenter.restoreRetainedData(pluginID: entry.id) } }
                }
                if entry.hasManagementRecord && !entry.isBundled {
                    Divider()
                    Button("卸载（保留数据）") { run { await presenter.uninstallRetainingData(pluginID: entry.id) } }
                    Button("清除数据并卸载…", role: .destructive) { _ = presenter.requestPurgeConfirmation(pluginID: entry.id) }
                }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).fixedSize()
            .accessibilityLabel("“\(entry.displayName)”的更多操作")
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 8)
        .disabled(presenter.isActionInFlight)
    }

    private func status(for entry: PluginManagementEntry) -> String {
        if presenter.failedPluginID == entry.id && !entry.isActivated { return "操作未完成" }
        return entry.statusText
    }

    private func detail(for entry: PluginManagementEntry) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: entry.symbol).font(.title)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.displayName).font(.title2.bold())
                    HStack(spacing: 6) {
                        SettingsDesignStatusBadge(status(for: entry))
                        if entry.updateAvailable { SettingsDesignStatusBadge("有更新", tone: .info) }
                    }
                }
                Spacer()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(entry.summary.isEmpty ? "独立安装的功能插件" : entry.summary)
                        .foregroundStyle(.secondary)
                    SettingsDesignSectionCard(title: "概览") {
                        LabeledContent("运行状态", value: status(for: entry))
                        LabeledContent("运行模式", value: entry.executionModeLabel ?? "未知")
                        LabeledContent("版本", value: entry.activeVersion?.description ?? "未安装")
                        LabeledContent("插件 ID", value: entry.id.rawValue).textSelection(.enabled)
                    }
                    if !entry.mcpToolNames.isEmpty {
                        SettingsDesignSectionCard(title: "MCP 工具") {
                            ForEach(entry.mcpToolNames, id: \.self) { name in
                                Text(name).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                            }
                        }
                    }
                    SettingsDesignSectionCard(title: "来源与运行检查") {
                        Label(entry.trustText, systemImage: "signature")
                        Text(entry.healthText).foregroundStyle(.secondary)
                    }
                    SettingsDesignSectionCard(title: "所需权限") {
                        if entry.declaredCapabilities.isEmpty { Text("没有声明额外能力").foregroundStyle(.secondary) }
                        ForEach(entry.declaredCapabilities, id: \.self) { capability in
                            HStack {
                                Text(capabilityTitle(capability))
                                Spacer()
                                Text(entry.grantedCapabilities.contains(capability) ? "已确认" : "未确认")
                                    .foregroundStyle(entry.grantedCapabilities.contains(capability) ? Color.secondary : Color.orange)
                            }
                        }
                        Text("这里显示的是插件能力授权。屏幕录制、辅助功能等系统权限仍需在 macOS 中单独授予（见「权限与系统」页）。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(2)
            }
            HStack(spacing: 8) {
                Button("完成") { selectedPlugin = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                if entry.hasHostSettings, let onOpenPluginSettings {
                    Button("打开设置页") {
                        selectedPlugin = nil
                        onOpenPluginSettings(entry.id)
                    }
                }
                Button("关闭") { selectedPlugin = nil }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 490, height: 500)
    }

    private var progressText: String {
        guard let action = presenter.currentAction else { return "正在刷新插件…" }
        switch action {
        case .enable: return "正在确认权限并启动插件…"
        case .activate: return "正在启动插件…"
        case .disable: return "正在停止插件…"
        case .update: return "正在验证并更新插件…"
        case .installPlaceholder: return "正在选择、验证并安装插件…"
        case .openSettings: return "正在打开插件设置…"
        case .uninstallRetainData, .uninstallPurgeData: return "正在卸载插件…"
        case .restoreRetainedData: return "正在恢复插件数据…"
        }
    }

    private func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !presenter.isActionInFlight, providers.count == 1, let provider = providers.first else { return false }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            guard let url else { return }
            Task { @MainActor in _ = await presenter.install(from: url) }
        }
        return true
    }

    private func run(_ operation: @escaping @MainActor () async -> Bool) {
        Task { @MainActor in _ = await operation() }
    }
}

// 插件管理页现为宿主统一设置页的「插件管理」tab（HostSettingsPageView
// 内嵌本视图），不再单独开窗；窗口常驻复用与显形重载口径见 HostSettingsPageWindow。
