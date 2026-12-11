import AppKit
import PluginSDK
import PluginUI
import SwiftUI
import UniformTypeIdentifiers

struct PluginManagementPageView: View {
    @State private var presenter: PluginManagementPagePresenter
    @State private var searchText = ""
    @State private var selectedPlugin: PluginManagementEntry?
    @State private var isDropTargeted = false
    @State private var showErrorDetails = false

    init(presenter: PluginManagementPagePresenter) {
        _presenter = State(initialValue: presenter)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                TextField("搜索插件", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("搜索已安装插件")
                Button { run { await presenter.installPlaceholder() } } label: {
                    Label("安装插件…", systemImage: "plus")
                }
                .keyboardShortcut("o", modifiers: .command)
                Button { run { await presenter.refresh(); return true } } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("刷新插件与运行状态")
                .accessibilityLabel("刷新插件列表")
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
            content
            HStack {
                Image(systemName: "shippingbox")
                Text("拖入插件 ZIP 或文件夹即可安装")
                Spacer()
                Text("\(presenter.entries.filter(\.isActivated).count) 个运行中 · \(presenter.entries.filter(\.hasManagementRecord).count) 个已安装")
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(minWidth: 600, minHeight: 420)
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12).stroke(.tint, style: StrokeStyle(lineWidth: 2, dash: [8]))
                    .padding(6).allowsHitTesting(false)
            }
        }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $isDropTargeted, perform: acceptDrop)
        .task { await presenter.load() }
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

    @ViewBuilder private var content: some View {
        if case .loading = presenter.state {
            emptyState(title: "正在读取插件…", subtitle: "请稍候", symbol: "puzzlepiece.extension")
        } else if case .failed(let category) = presenter.state {
            emptyState(title: "无法读取插件列表", subtitle: category.explanation, symbol: "exclamationmark.triangle")
        } else if presenter.entries.isEmpty {
            emptyState(title: "按需安装你的工具", subtitle: "MacTool 本体只负责管理插件。点击“安装插件”或拖入 ZIP 文件开始。", symbol: "puzzlepiece.extension")
        } else if visibleEntries.isEmpty {
            emptyState(title: "没有找到匹配的插件", subtitle: "换个名称或插件 ID 试试。", symbol: "magnifyingglass")
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(visibleEntries) { entry in
                        row(for: entry)
                        if entry.id != visibleEntries.last?.id { Divider().padding(.leading, 52) }
                    }
                }
            }
            .background(.background, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private var visibleEntries: [PluginManagementEntry] { presenter.sections.flatMap(\.entries) }

    private func emptyState(title: String, subtitle: String, symbol: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 32)).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(subtitle).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(for entry: PluginManagementEntry) -> some View {
        HStack(spacing: 12) {
            Image(systemName: entry.symbol).font(.title2).foregroundStyle(.tint)
                .frame(width: 36, height: 40).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(entry.displayName).font(.headline)
                    Text(status(for: entry)).font(.caption)
                        .foregroundStyle(entry.isActivated ? Color.green : Color.secondary)
                    if entry.updateAvailable { Text("有更新").font(.caption).foregroundStyle(.blue) }
                }
                Text(entry.summary.isEmpty ? "独立安装的功能插件" : entry.summary)
                    .font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 8)
            if presenter.currentAction?.pluginID == entry.id { ProgressView().controlSize(.small) }
            if presenter.isAvailable(.activate(entry.id)) {
                Button(presenter.failedPluginID == entry.id ? "重试启动" : "启动") { run { await presenter.activate(pluginID: entry.id) } }
            }
            if entry.hasSettings {
                Button("设置") { run { await presenter.openSettings(pluginID: entry.id) } }
                    .disabled(!entry.isActivated)
                    .help(entry.isActivated ? "打开插件设置" : "先启用并启动插件，即可打开设置")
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
        .padding(12)
        .disabled(presenter.isActionInFlight)
    }

    private func status(for entry: PluginManagementEntry) -> String {
        if presenter.failedPluginID == entry.id && !entry.isActivated { return "操作未完成" }
        return entry.statusText
    }

    private func detail(for entry: PluginManagementEntry) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: entry.symbol).font(.title)
                Text(entry.displayName).font(.title2.bold())
                Spacer()
                Button("完成") { selectedPlugin = nil }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(entry.summary).foregroundStyle(.secondary)
                    LabeledContent("运行状态", value: status(for: entry))
                    LabeledContent("版本", value: entry.activeVersion?.description ?? "未安装")
                    LabeledContent("插件 ID", value: entry.id.rawValue).textSelection(.enabled)
                    Divider()
                    Text("来源与运行检查").font(.headline)
                    Label(entry.trustText, systemImage: "signature")
                    Text(entry.healthText).foregroundStyle(.secondary)
                    Divider()
                    Text("所需权限").font(.headline)
                    if entry.declaredCapabilities.isEmpty { Text("没有声明额外能力").foregroundStyle(.secondary) }
                    ForEach(entry.declaredCapabilities, id: \.self) { capability in
                        HStack {
                            Text(capabilityTitle(capability))
                            Spacer()
                            Text(entry.grantedCapabilities.contains(capability) ? "已确认" : "未确认").foregroundStyle(.secondary)
                        }
                    }
                    Text("这里显示的是插件能力授权。屏幕录制、辅助功能等系统权限仍需在 macOS 中单独授予。")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(2)
            }
        }
        .padding(24).frame(width: 490, height: 480)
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

/// 窗口关闭回调：窗口关闭时通知持有方清引用；持有方配合
/// `isReleasedWhenClosed = true`，重开时新建窗口与视图状态，
/// 避免窗口永久驻留、重开只呈现首次加载的陈旧数据。
final class WindowCloseDelegate: NSObject, NSWindowDelegate {
    private let onClose: @MainActor () -> Void

    init(onClose: @escaping @MainActor () -> Void) { self.onClose = onClose }

    func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated { onClose() }
    }
}

/// 管理页窗口静态呈现入口（供 AppDelegate 后续一行接线）。
@MainActor
enum PluginManagementPageWindow {
    /// 持有窗口直至关闭；关闭后清引用并释放（见 WindowCloseDelegate）。
    private static var retainedWindow: NSWindow?
    /// 关闭回调持有者（窗口 delegate 为弱引用，须静态持有至关闭）。
    private static var closeDelegate: WindowCloseDelegate?

    /// 呈现管理页窗口；重复调用仅激活既有窗口，不重复创建。
    static func present(platform: ProductionPluginPlatform) {
        if let window = retainedWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let presenter = PluginManagementPagePresenter(
            handler: platform.makePluginManagementPageHandler()
        )
        let hostingView = NSHostingView(
            rootView: PluginManagementPageView(presenter: presenter)
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 560),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "插件管理"
        window.contentView = hostingView
        window.center()
        window.isReleasedWhenClosed = true
        let delegate = WindowCloseDelegate { retainedWindow = nil; closeDelegate = nil }
        window.delegate = delegate
        closeDelegate = delegate
        retainedWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
