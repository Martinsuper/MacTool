//
// InteractiveUIHostView.swift
// MacTool 插件平台 · PluginUI 模块 · InteractiveUI
//
// 交互式声明式视图宿主（docs/unified-ts-plugin-platform-design.md 第 5.1 节）：
// - `InteractiveUIHostModel` 持有当前 `InteractiveUIView` 并把三类子视图
//   （list/detail/form）的交互统一转成 `InteractiveUIEvent` 经注入回调
//   发出，宿主据此路由到插件命令；
// - `InteractiveActionPanelView` 为通用动作条（copy/paste/openURL/
//   runCallback/submit），供列表行动作、详情动作与表单动作共用；
// - `InteractiveMarkdownView` 以 AttributedString 的 Markdown 解析渲染
//   正文，解析失败降级为纯文本（不渲染 HTML）。
//

import Foundation
import PluginSDK
import SwiftUI

// MARK: - Markdown 渲染

/// 轻量 Markdown 渲染：优先 AttributedString 解析，失败显示原文。
public struct InteractiveMarkdownView: View {
    private let markdown: String

    public init(markdown: String) {
        self.markdown = markdown
    }

    public var body: some View {
        if let attributed = try? AttributedString(markdown: markdown) {
            Text(attributed)
                .textSelection(.enabled)
        } else {
            Text(markdown)
                .textSelection(.enabled)
        }
    }
}

// MARK: - 通用动作条

/// 通用动作条：按序渲染动作按钮，destructive 样式用红色，
/// 点击经 `onTrigger` 把动作与其上下文条目标识交还调用方转成事件。
public struct InteractiveActionPanelView: View {
    private let actions: [InteractiveAction]
    private let onTrigger: (InteractiveAction) -> Void

    public init(
        actions: [InteractiveAction],
        onTrigger: @escaping (InteractiveAction) -> Void
    ) {
        self.actions = actions
        self.onTrigger = onTrigger
    }

    public var body: some View {
        if !actions.isEmpty {
            HStack(spacing: 8) {
                ForEach(actions, id: \.id) { action in
                    actionButton(action)
                }
                Spacer()
            }
        }
    }

    private func actionButton(_ action: InteractiveAction) -> some View {
        Button(action.title) {
            onTrigger(action)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .foregroundStyle(action.style == .destructive ? Color.red : Color.primary)
        .help(action.shortcut ?? "")
    }
}

// MARK: - 宿主模型

/// 交互视图宿主模型：当前视图 + 事件分发缝隙（纯状态，可单测）。
/// `dispatch` 是唯一事件出口，子视图一律经此发出 `InteractiveUIEvent`。
@MainActor
public final class InteractiveUIHostModel: ObservableObject {
    /// 当前渲染的交互视图。
    @Published public private(set) var view: InteractiveUIView

    /// 事件回调（注入缝隙；宿主负责路由到插件命令或本地动作）。
    public var onEvent: (@MainActor (InteractiveUIEvent) -> Void)?

    public init(
        view: InteractiveUIView,
        onEvent: (@MainActor (InteractiveUIEvent) -> Void)? = nil
    ) {
        self.view = view
        self.onEvent = onEvent
    }

    /// 整视图替换（插件回推新视图时调用）。
    public func update(view newView: InteractiveUIView) {
        view = newView
    }

    /// 分发一个交互事件到宿主回调。
    public func dispatch(_ event: InteractiveUIEvent) {
        onEvent?(event)
    }

    /// 关闭当前视图（发出 viewClosed）。
    public func close() {
        dispatch(.viewClosed)
    }
}

// MARK: - 宿主视图

/// 交互视图宿主：按 `InteractiveUIView` 种类分发到列表/详情/表单渲染器，
/// 并把三者的交互事件统一转发给注入回调。
public struct InteractiveUIHostView: View {
    @StateObject private var model: InteractiveUIHostModel

    public init(
        view: InteractiveUIView,
        onEvent: (@MainActor (InteractiveUIEvent) -> Void)? = nil
    ) {
        _model = StateObject(wrappedValue: InteractiveUIHostModel(view: view, onEvent: onEvent))
    }

    /// 以既有模型构造（宿主需要主动 update/close 时使用）。
    public init(model: InteractiveUIHostModel) {
        _model = StateObject(wrappedValue: model)
    }

    public var body: some View {
        Group {
            switch model.view {
            case .list(let listView):
                HostInteractiveListView(view: listView) { event in
                    model.dispatch(event)
                }
            case .detail(let detailView):
                HostInteractiveDetailView(view: detailView) { event in
                    model.dispatch(event)
                }
            case .form(let formView):
                HostInteractiveFormView(view: formView) { event in
                    model.dispatch(event)
                }
            }
        }
    }
}
