//
// CommandPaletteView.swift
// MacTool 插件平台 · PluginUI 模块 · CommandPalette
//
// 命令面板视图：顶部搜索框 + 结果列表（或已推入的 InteractiveUIHostView、
// 或 Cmd+K 动作面板）+ 底部快捷键提示栏。
// 键盘：上/下切换、回车确认、Cmd+K 动作面板、Esc 逐层退回——
// 面板宿主（CommandPalettePanelController）先在窗口层截获这些键，
// 本视图的 onKeyPress 为非面板内嵌场景兜底（不会双重触发）。
//

import Foundation
import PluginSDK
import SwiftUI

/// 命令面板内容视图。
public struct CommandPaletteView: View {
    @ObservedObject private var model: CommandPaletteModel
    private let onRequestClose: (@MainActor () -> Void)?

    @FocusState private var isSearchFocused: Bool

    public init(
        model: CommandPaletteModel,
        onRequestClose: (@MainActor () -> Void)? = nil
    ) {
        self.model = model
        self.onRequestClose = onRequestClose
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            searchHeader
            Divider()
            content
            Divider()
            footerBar
        }
        .frame(width: 680, height: 440)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onAppear {
            isSearchFocused = true
        }
        .onKeyPress(.downArrow) {
            model.moveSelectionDown()
            return .handled
        }
        .onKeyPress(.upArrow) {
            model.moveSelectionUp()
            return .handled
        }
        .onKeyPress(.return) {
            handleConfirm()
            return .handled
        }
        .onKeyPress(.escape) {
            handleEscape()
            return .handled
        }
        // Cmd+K 由面板层（CommandPalettePanel.keyDown）在窗口层截获；
        // 内嵌场景经底部动作条/行内动作进入，视图层不再重复注册。
    }

    // MARK: 搜索头

    private var searchHeader: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Color.secondary)
            TextField("搜索命令、应用或动作…", text: $model.query)
                .textFieldStyle(.plain)
                .font(.system(size: 16))
                .focused($isSearchFocused)
            if model.isShowingPushedView {
                Button {
                    _ = model.handleEscape()
                } label: {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(.borderless)
                .help("返回（Esc）")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: 内容区

    @ViewBuilder
    private var content: some View {
        if let currentView = model.currentView {
            InteractiveUIHostView(view: currentView) { event in
                model.dispatch(event: event)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.isActionPanelPresented {
            actionPanel
        } else {
            resultsList
        }
    }

    private var resultsList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if model.results.isEmpty {
                        Text(model.query.isEmpty ? "暂无可用条目" : "无匹配结果")
                            .foregroundStyle(Color.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 24)
                    }
                    ForEach(Array(model.results.enumerated()), id: \.element.id) { index, entry in
                        resultRow(entry, index: index)
                            .id(entry.id)
                    }
                }
                .padding(6)
            }
            .onChange(of: model.selectedIndex) { _, newIndex in
                guard model.results.indices.contains(newIndex) else { return }
                withAnimation(.easeOut(duration: 0.08)) {
                    proxy.scrollTo(model.results[newIndex].id, anchor: .center)
                }
            }
        }
    }

    private func resultRow(_ entry: CommandPaletteEntry, index: Int) -> some View {
        Button {
            model.selectEntry(id: entry.id)
            handleConfirm()
        } label: {
            HStack(spacing: 10) {
                entryIcon(entry)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title)
                        .lineLimit(1)
                    if let subtitle = entry.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                if let pluginName = entry.pluginName, !pluginName.isEmpty {
                    Text(pluginName)
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.15))
                        .cornerRadius(4)
                }
                if let shortcut = entry.shortcut, !shortcut.isEmpty {
                    Text(shortcut)
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                index == model.selectedIndex
                    ? Color(nsColor: .selectedContentBackgroundColor).opacity(0.45)
                    : Color.clear
            )
            .cornerRadius(6)
            .overlay {
                if index == model.selectedIndex {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color(nsColor: .selectedContentBackgroundColor), lineWidth: 1)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func entryIcon(_ entry: CommandPaletteEntry) -> some View {
        Image(systemName: symbolName(for: entry))
            .frame(width: 20)
            .foregroundStyle(Color.secondary)
    }

    private func symbolName(for entry: CommandPaletteEntry) -> String {
        switch entry.kind {
        case .pluginCommand:
            return "app.badge"
        case .localApplication:
            return "square.grid.2x2"
        case .action:
            return "bolt"
        }
    }

    // MARK: 动作面板

    private var actionPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let selected = model.selectedEntry {
                Text("\(selected.title) 的动作")
                    .font(.headline)
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(model.selectedEntryActions.enumerated()), id: \.element.id) { index, action in
                        Button {
                            model.triggerActionPanelItem(at: index)
                        } label: {
                            HStack(spacing: 10) {
                                Text(action.title)
                                    .foregroundStyle(action.style == .destructive ? Color.red : Color.primary)
                                Spacer()
                                if let shortcut = action.shortcut, !shortcut.isEmpty {
                                    Text(shortcut)
                                        .font(.caption)
                                        .foregroundStyle(Color.secondary)
                                }
                            }
                            .contentShape(Rectangle())
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(6)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: 底部快捷键栏

    private var footerBar: some View {
        HStack(spacing: 16) {
            shortcutHint("↑↓", "选择")
            shortcutHint("⏎", "打开")
            shortcutHint("⌘K", "动作")
            shortcutHint("esc", model.isShowingPushedView ? "返回" : "关闭")
            Spacer()
            if let selected = model.selectedEntry {
                Text(selected.title)
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }
        }
        .font(.caption)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func shortcutHint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(key)
                .fontWeight(.semibold)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.secondary.opacity(0.15))
                .cornerRadius(4)
            Text(label)
                .foregroundStyle(Color.secondary)
        }
    }

    // MARK: 键盘动作

    private func handleConfirm() {
        guard !model.isActionPanelPresented else { return }
        Task { @MainActor in
            _ = await model.confirmSelection()
        }
    }

    private func handleEscape() {
        switch model.handleEscape() {
        case .dismissedActionPanel, .poppedView:
            break
        case .shouldClose:
            onRequestClose?()
        }
    }
}
