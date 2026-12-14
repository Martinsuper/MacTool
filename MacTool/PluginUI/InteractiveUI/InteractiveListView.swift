//
// InteractiveListView.swift
// MacTool 插件平台 · PluginUI 模块 · InteractiveUI
//
// 交互列表视图（`InteractiveUIView.list`，第 5.1 节）：
// - 分区渲染 sections，行内展示标题/副标题/图标与 accessories 标签；
// - 选中行后右侧预览 `detailMarkdown` 并呈现该行动作条，点击动作
//   发出 actionTriggered（携带 itemID）；
// - 搜索框变更按 `throttleSearchMs` 节流后发出 searchChanged
//   （缺省 200ms）；isLoading 时展示进度遮罩。
//

import Foundation
import PluginSDK
import SwiftUI

/// 列表渲染器：左列表（分区）+ 右侧详情预览与动作条。
public struct HostInteractiveListView: View {
    private let view: InteractiveListView
    private let onEvent: (InteractiveUIEvent) -> Void

    @State private var searchText: String
    @State private var selectedItemID: String?
    @State private var searchTask: Task<Void, Never>?

    /// 缺省搜索节流（毫秒），视图未声明 throttleSearchMs 时使用。
    public static let defaultThrottleSearchMs = 200

    public init(
        view: InteractiveListView,
        onEvent: @escaping (InteractiveUIEvent) -> Void
    ) {
        self.view = view
        self.onEvent = onEvent
        _searchText = State(initialValue: view.searchText ?? "")
        _selectedItemID = State(
            initialValue: view.sections.first?.items.first?.id
        )
    }

    /// 节流毫秒数（视图声明优先）。
    public var throttleMs: Int {
        view.throttleSearchMs ?? Self.defaultThrottleSearchMs
    }

    /// 当前选中行（跨分区按 id 查找）。
    public var selectedItem: InteractiveListItem? {
        allItems.first { $0.id == selectedItemID }
    }

    private var allItems: [InteractiveListItem] {
        view.sections.flatMap(\.items)
    }

    public var body: some View {
        ZStack {
            VStack(alignment: .leading, spacing: 8) {
                searchField
                HStack(alignment: .top, spacing: 12) {
                    listPane
                        .frame(maxWidth: .infinity)
                    detailPane
                }
            }
            if view.isLoading {
                ProgressView()
                    .controlSize(.large)
            }
        }
        .padding(12)
        .onChange(of: searchText) { _, newValue in
            scheduleSearchChanged(newValue)
        }
        .onDisappear {
            searchTask?.cancel()
            searchTask = nil
        }
    }

    // MARK: 搜索与节流

    @ViewBuilder
    private var searchField: some View {
        if view.searchPlaceholder != nil || !searchText.isEmpty {
            TextField(view.searchPlaceholder ?? "搜索", text: $searchText)
                .textFieldStyle(.roundedBorder)
        }
    }

    /// 节流发出 searchChanged：新输入取消前次待发（debounce 口径）。
    private func scheduleSearchChanged(_ query: String) {
        searchTask?.cancel()
        let throttle = throttleMs
        let emit = onEvent
        searchTask = Task { @MainActor in
            if throttle > 0 {
                try? await Task.sleep(nanoseconds: UInt64(throttle) * 1_000_000)
            }
            guard !Task.isCancelled else { return }
            emit(.searchChanged(query: query))
        }
    }

    // MARK: 列表区

    private var listPane: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(view.sections) { section in
                    sectionBlock(section)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func sectionBlock(_ section: InteractiveListSection) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let title = section.title {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.secondary)
            }
            ForEach(section.items) { item in
                itemRow(item)
            }
        }
    }

    private func itemRow(_ item: InteractiveListItem) -> some View {
        Button {
            selectedItemID = item.id
        } label: {
            HStack(spacing: 8) {
                itemIcon(item)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .lineLimit(1)
                    if let subtitle = item.subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                accessoryChips(item.accessories)
            }
            .contentShape(Rectangle())
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .background(
                selectedItemID == item.id
                    ? Color(nsColor: .selectedContentBackgroundColor).opacity(0.35)
                    : Color.clear
            )
            .cornerRadius(6)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func itemIcon(_ item: InteractiveListItem) -> some View {
        if let icon = item.icon, !icon.isEmpty {
            Image(systemName: icon)
                .frame(width: 20)
        } else {
            Image(systemName: "doc.text")
                .foregroundStyle(Color.secondary)
                .frame(width: 20)
        }
    }

    private func accessoryChips(_ accessories: [InteractiveAccessory]) -> some View {
        HStack(spacing: 4) {
            ForEach(Array(accessories.enumerated()), id: \.offset) { _, accessory in
                accessoryChip(accessory)
            }
        }
    }

    @ViewBuilder
    private func accessoryChip(_ accessory: InteractiveAccessory) -> some View {
        let label = accessory.tag ?? accessory.text
        if let label, !label.isEmpty {
            Text(label)
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(chipColor(accessory.color).opacity(0.18))
                .foregroundStyle(chipColor(accessory.color))
                .cornerRadius(4)
        } else if let icon = accessory.icon, !icon.isEmpty {
            Image(systemName: icon)
                .foregroundStyle(Color.secondary)
        }
    }

    /// 附件颜色名映射（未知色回退次级前景色）。
    private func chipColor(_ name: String?) -> Color {
        switch name {
        case "red": return .red
        case "green": return .green
        case "blue": return .blue
        case "orange": return .orange
        case "purple": return .purple
        case "pink": return .pink
        case "yellow": return .yellow
        default: return .secondary
        }
    }

    // MARK: 详情预览区

    @ViewBuilder
    private var detailPane: some View {
        if let item = selectedItem {
            VStack(alignment: .leading, spacing: 8) {
                if let markdown = item.detailMarkdown {
                    ScrollView {
                        InteractiveMarkdownView(markdown: markdown)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.title).font(.headline)
                        if let subtitle = item.subtitle {
                            Text(subtitle).foregroundStyle(Color.secondary)
                        }
                    }
                }
                InteractiveActionPanelView(actions: item.actions) { action in
                    onEvent(.actionTriggered(
                        actionID: action.id, itemID: item.id, values: nil
                    ))
                }
            }
            .frame(maxWidth: .infinity)
        } else {
            Text("未选择条目")
                .foregroundStyle(Color.secondary)
                .frame(maxWidth: .infinity)
        }
    }
}
