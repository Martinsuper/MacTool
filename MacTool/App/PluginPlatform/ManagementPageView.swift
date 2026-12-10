//
// ManagementPageView.swift
// MacTool App · PluginPlatform（应用组装面，不引用任何业务 Controller）
//
// 插件管理页面 SwiftUI 视图（T42）：列表 + 分组 + 搜索 + 行内按钮
// （启用/停用/激活、更新、卸载菜单保留/清除、恢复保留数据）。
// 视图仅负责呈现与转发动作：不直接读写存储/目录，全部经
// PluginUI Presenter 与注入处理协议完成；卸载清除经系统确认
// 对话框调用 Presenter 两步流程（请求 → 确认，取消零副作用）。
//
// 页面入口：PluginManagementPageWindow.present(platform:) 为静态
// 呈现入口（由窗口承载视图），供 AppDelegate 后续一行接线调用：
//   PluginManagementPageWindow.present(platform: platform)
// 本波次不修改 AppDelegate。
//

import AppKit
import Foundation
import PluginSDK
import PluginUI
import SwiftUI

/// 插件管理页面视图：由窗口承载，行为全部转发 Presenter。
struct PluginManagementPageView: View {
    /// 页面 Presenter（页面状态与动作的唯一来源）。
    @State private var presenter: PluginManagementPagePresenter
    /// 搜索文本（同步至 Presenter，过滤口径为 ID/显示名子串）。
    @State private var searchText = ""
    /// 异步动作完成后强制重读 Presenter 状态的刷新标记。
    @State private var refreshTick = 0

    /// 以注入 Presenter 构造。
    init(presenter: PluginManagementPagePresenter) {
        _presenter = State(initialValue: presenter)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 顶部工具条：搜索、安装占位、刷新
            HStack {
                TextField("搜索插件 ID 或名称", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                Button("安装插件…") {
                    runAction { await presenter.installPlaceholder() }
                }
                Button("刷新") {
                    runAction {
                        await presenter.refresh()
                        return true
                    }
                }
            }
            if let category = presenter.actionErrorCategory {
                // 失败仅呈现类别令牌，不回显底层错误正文。
                Text("操作失败（类别 \(category.rawValue)）")
                    .foregroundStyle(.red)
                    .font(.caption)
            }
            content
        }
        .padding(12)
        .frame(minWidth: 560, minHeight: 380)
        .task {
            await presenter.load()
            // Presenter 非 Observable，状态变化不会自动触发重绘：
            // 与 runAction 同口径补刷新标记，否则首次加载完成后
            // 界面会一直停在加载中（与动作按钮路径实测一致）。
            refreshTick += 1
        }
        .onChange(of: searchText) { _, newValue in
            presenter.searchText = newValue
        }
        .alert("清除插件数据？", isPresented: purgeAlertBinding) {
            Button("取消", role: .cancel) {
                presenter.cancelPurgeConfirmation()
                refreshTick += 1
            }
            Button("清除并卸载", role: .destructive) {
                runAction { await presenter.confirmPurgeUninstall() }
            }
        } message: {
            Text(purgeMessageText)
        }
    }

    /// 主体状态：加载中 / 空 / 失败 / 列表（字段读取计入 refreshTick）。
    @ViewBuilder
    private var content: some View {
        // 视图构建器需读取状态以订阅刷新（保留显式绑定形态）。
        // swiftlint:disable:next redundant_discardable_let
        let _ = refreshTick
        switch presenter.state {
        case .loading:
            HStack {
                ProgressView()
                Text("正在加载插件列表…")
            }
        case .empty:
            Text("尚未安装任何插件。")
                .foregroundStyle(.secondary)
        case .failed(let category):
            VStack(alignment: .leading, spacing: 8) {
                Text("插件列表加载失败（类别 \(category.rawValue)）")
                    .foregroundStyle(.red)
                Button("重试") {
                    runAction {
                        await presenter.load()
                        return true
                    }
                }
            }
        case .loaded:
            List {
                ForEach(presenter.sections, id: \.group) { section in
                    Section(header: Text(section.group.title)) {
                        ForEach(section.entries) { entry in
                            row(for: entry)
                        }
                    }
                }
            }
        }
    }

    /// 单行：身份、版本、意图/激活/能力/健康/信任标签与行内动作。
    @ViewBuilder
    private func row(for entry: PluginManagementEntry) -> some View {
        let pluginID = entry.pluginID
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(entry.displayName).bold()
                Text(pluginID.rawValue)
                    .foregroundStyle(.secondary)
                    .font(.caption)
                if let version = entry.activeVersion {
                    Text(version.description).font(.caption)
                }
                if entry.isActivated {
                    Text("已激活").font(.caption)
                }
                if entry.updateAvailable {
                    Text("有可用更新").font(.caption)
                }
                if entry.hasRetainedData {
                    Text("有保留数据").font(.caption)
                }
            }
            HStack(spacing: 8) {
                Text("健康 \(entry.healthLabel.rawValue)")
                Text("信任 \(entry.trustLabel.rawValue)")
                if !entry.grantedCapabilities.isEmpty {
                    Text("能力 \(entry.grantedCapabilities.map(\.rawValue).joined(separator: ", "))")
                        .lineLimit(1)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                if presenter.isAvailable(.enable(pluginID)) {
                    Button("启用") {
                        runAction { await presenter.enable(pluginID: pluginID) }
                    }
                }
                if presenter.isAvailable(.activate(pluginID)) {
                    Button("激活") {
                        runAction { await presenter.activate(pluginID: pluginID) }
                    }
                }
                if presenter.isAvailable(.disable(pluginID)) {
                    Button("停用") {
                        runAction { await presenter.disable(pluginID: pluginID) }
                    }
                }
                if presenter.isAvailable(.update(pluginID)) {
                    Button("更新") {
                        runAction { await presenter.update(pluginID: pluginID) }
                    }
                }
                if presenter.isAvailable(.restoreRetainedData(pluginID)) {
                    Button("恢复保留数据") {
                        runAction {
                            await presenter.restoreRetainedData(pluginID: pluginID)
                        }
                    }
                }
                if entry.hasManagementRecord {
                    Menu("卸载") {
                        Button("保留数据并卸载") {
                            runAction {
                                await presenter.uninstallRetainingData(
                                    pluginID: pluginID
                                )
                            }
                        }
                        Button("清除数据并卸载…", role: .destructive) {
                            if presenter.requestPurgeConfirmation(pluginID: pluginID) {
                                refreshTick += 1
                            }
                        }
                    }
                    .disabled(presenter.isActionInFlight)
                }
            }
            .controlSize(.small)
            .disabled(presenter.isActionInFlight)
        }
        .padding(.vertical, 2)
    }

    /// 清除确认说明文本（无待确认时为空串）。
    private var purgeMessageText: String {
        presenter.pendingPurgeConfirmation.map {
            "将卸载插件 \($0.rawValue) 并清除其数据，此操作不可撤销。"
        } ?? ""
    }

    /// 清除确认对话框呈现绑定：标记存在即呈现，关闭即取消请求。
    private var purgeAlertBinding: Binding<Bool> {
        Binding(
            get: { presenter.pendingPurgeConfirmation != nil },
            set: { isPresented in
                if !isPresented {
                    presenter.cancelPurgeConfirmation()
                }
            }
        )
    }

    /// 在主线程执行 Presenter 动作，完成后刷新呈现。
    private func runAction(
        _ operation: @escaping @MainActor () async -> Bool
    ) {
        Task { @MainActor in
            _ = await operation()
            refreshTick += 1
        }
    }
}

/// 管理页窗口静态呈现入口（供 AppDelegate 后续一行接线）。
@MainActor
enum PluginManagementPageWindow {
    /// 持有窗口（防止关闭后指针失效，与呈现生命周期一致）。
    private static var retainedWindow: NSWindow?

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
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "插件管理"
        window.contentView = hostingView
        window.center()
        window.isReleasedWhenClosed = false
        retainedWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
