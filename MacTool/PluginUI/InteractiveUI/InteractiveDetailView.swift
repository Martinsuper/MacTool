//
// InteractiveDetailView.swift
// MacTool 插件平台 · PluginUI 模块 · InteractiveUI
//
// 交互详情视图（`InteractiveUIView.detail`，第 5.1 节）：
// - 左侧 Markdown 正文，右侧 metadata 属性栏（label/value/color）；
// - 底部通用动作条，点击发出 actionTriggered（无归属条目）。
//

import Foundation
import PluginSDK
import SwiftUI

/// 详情渲染器：正文 + 元数据栏 + 动作条。
public struct HostInteractiveDetailView: View {
    private let view: InteractiveDetailView
    private let onEvent: (InteractiveUIEvent) -> Void

    /// 元数据栏宽度（pt）。
    public static let metadataColumnWidth: CGFloat = 220

    public init(
        view: InteractiveDetailView,
        onEvent: @escaping (InteractiveUIEvent) -> Void
    ) {
        self.view = view
        self.onEvent = onEvent
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let navigationTitle = view.navigationTitle {
                Text(navigationTitle)
                    .font(.headline)
            }
            HStack(alignment: .top, spacing: 12) {
                ScrollView {
                    InteractiveMarkdownView(markdown: view.markdown)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity)
                if !view.metadata.isEmpty {
                    metadataColumn
                        .frame(width: Self.metadataColumnWidth)
                }
            }
            InteractiveActionPanelView(actions: view.actions) { action in
                onEvent(.actionTriggered(actionID: action.id, itemID: nil, values: nil))
            }
        }
        .padding(12)
    }

    private var metadataColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(view.metadata) { entry in
                metadataRow(entry)
                if entry.id != view.metadata.last?.id {
                    Divider()
                }
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(8)
    }

    private func metadataRow(_ entry: InteractiveDetailMetadata) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if let color = entry.color, !color.isEmpty {
                    Circle()
                        .fill(metadataColor(color))
                        .frame(width: 8, height: 8)
                }
                Text(entry.label)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.secondary)
            }
            Text(entry.value)
                .font(.callout)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 元数据颜色名映射（未知色回退次级色，与列表附件同口径）。
    private func metadataColor(_ name: String) -> Color {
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
}
