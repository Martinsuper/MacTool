//
// HostPluginManagementView.swift
// MacTool App · PluginPlatform（应用组装面，不引用任何业务 Controller）
//
// 宿主统一设置页的插件管理区（第三层）：经清单声明的 `<插件ID>.manage`
// 命令取 PluginManagementDescriptor（状态/动作/热键/列表），通用渲染为
// 状态卡、动作按钮、录制器与列表编辑器；一切变更经同一命令回插件进程
// 执行并刷新描述。本视图不内置任何插件业务知识，凭据类数据不在协议内。
//

import AppKit
import CoreTypes
import Foundation
import PluginSDK
import PluginUI
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 管理区模型与视图

/// 插件管理区共享状态模型：描述加载/命令执行/列表编辑状态的唯一来源，
/// 供统计条、操作列与列表区共用同一份 descriptor（操作后计数实时一致）。
@MainActor
@Observable
final class HostPluginManagementModel {
    let platform: ProductionPluginPlatform
    let pluginID: PluginID
    var commandID: CommandID
    var isAvailable: Bool

    /// 长列表搜索文本（按列表 key 隔离）。
    var searchTexts: [String: String] = [:]
    var descriptor: PluginManagementDescriptor?
    var isLoading = false
    var loadFailedCategory: String?
    var isBusy = false
    var infoText: String?
    var errorText: String?
    var pendingAction: PluginSDK.PluginManagementAction?
    var pendingDeleteListID: String?
    var pendingDeleteItem: PluginManagementItem?
    var pendingDeleteTitle = ""
    var editing: ManagementEditorContext?

    struct ManagementEditorContext: Identifiable {
        let list: PluginManagementList
        let item: PluginManagementItem?
        var id: String { "\(list.key):\(item?.id ?? "new")" }
    }

    init(
        platform: ProductionPluginPlatform,
        pluginID: PluginID,
        commandID: CommandID,
        isAvailable: Bool
    ) {
        self.platform = platform
        self.pluginID = pluginID
        self.commandID = commandID
        self.isAvailable = isAvailable
    }

    private var options30s: CallOptions? {
        try? CallOptions(requestedTotalBudgetMs: 30_000)
    }

    /// 命令变更时重置描述相关状态（容器 onChange 调用）。
    func resetForCommandChange() {
        descriptor = nil
        loadFailedCategory = nil
        errorText = nil
        infoText = nil
    }

    /// 经宿主命令打开插件自有设置窗口（状态项 opensSettings 的「去配置」入口）。
    func openPluginSettings(commandID: CommandID) async {
        isBusy = true
        defer { isBusy = false }
        errorText = nil
        do {
            _ = try await platform.host.invokeCommand(commandID: commandID)
        } catch {
            errorText = "打开插件设置失败（类别 \(DeclarativeSettingsErrorCategory.token(for: error).rawValue)）"
        }
    }

    @ViewBuilder

    func filteredItems(_ list: PluginManagementList) -> [PluginManagementItem] {
        let query = (searchTexts[list.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return list.items }
        let needle = query.lowercased()
        return list.items.filter { item in
            let haystack = ([rowTitle(list: list, item: item), rowSubtitle(list: list, item: item)]
                + item.values.values.map { HostManagementValueFormatter.text($0) })
                .joined(separator: " ")
                .lowercased()
            return haystack.contains(needle)
        }
    }

    @ViewBuilder

    func urlText(list: PluginManagementList, item: PluginManagementItem) -> String? {
        guard let key = list.urlKey,
              case .string(let text)? = item.values[key], !text.isEmpty else { return nil }
        return text
    }

    func bindingForSearch(_ listKey: String) -> Binding<String> {
        Binding(
            get: { self.searchTexts[listKey] ?? "" },
            set: { self.searchTexts[listKey] = $0 }
        )
    }

    func rowTitle(list: PluginManagementList, item: PluginManagementItem) -> String {
        let keys = list.summaryKeys.isEmpty ? list.fields.map(\.key) : list.summaryKeys
        for key in keys {
            let text = displayText(list: list, key: key, value: item.values[key])
            if !text.isEmpty { return text }
        }
        return item.id
    }

    func rowSubtitle(list: PluginManagementList, item: PluginManagementItem) -> String {
        let keys = list.summaryKeys.isEmpty ? list.fields.map(\.key) : list.summaryKeys
        let texts = keys.dropFirst().map {
            displayText(list: list, key: $0, value: item.values[$0])
        }.filter { !$0.isEmpty }
        return texts.prefix(2).joined(separator: " · ")
    }

    func displayText(list: PluginManagementList, key: String, value: JSONValue?) -> String {
        guard let value else { return "" }
        let kind = list.fields.first { $0.key == key }?.kind
        if kind == .hotkey || kind == .inputChord || kind == .keySpec {
            if case .null = value { return "" }
            // 录制类值经录制器标签口径呈现（通用格式化对对象值返回空串）。
            let label = HostKeyRecorderView.label(for: kind?.rawValue ?? "", value: value)
            if !label.isEmpty { return label }
        }
        return HostManagementValueFormatter.text(value)
    }

    func valueIsSet(_ value: JSONValue) -> Bool {
        if case .null = value { return false }
        return true
    }

    func reloadIfNeeded() async {
        guard isAvailable, descriptor == nil, !isLoading else { return }
        await reload()
    }

    func reload() async {
        guard isAvailable, let options = options30s else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let output = try await platform.host.invokeCommand(
                commandID: commandID,
                input: PluginManagementRequest.describe().jsonValue,
                options: options
            )
            if let message = PluginManagementDescriptor.failureMessage(in: output) {
                loadFailedCategory = "businessFailure"
                errorText = message
                return
            }
            descriptor = PluginManagementDescriptor(json: output)
            loadFailedCategory = nil
        } catch {
            loadFailedCategory = DeclarativeSettingsErrorCategory.token(for: error).rawValue
        }
    }

    /// 执行一次管理操作：成功以返回描述刷新（并呈现 message），业务失败呈现原文。
    @discardableResult
    func perform(_ request: PluginManagementRequest, budgetMs: Int64 = 30_000) async -> Bool {
        guard let options = try? CallOptions(requestedTotalBudgetMs: budgetMs) else { return false }
        isBusy = true
        defer { isBusy = false }
        errorText = nil
        infoText = nil
        do {
            let output = try await platform.host.invokeCommand(
                commandID: commandID,
                input: request.jsonValue,
                options: options
            )
            if let message = PluginManagementDescriptor.failureMessage(in: output) {
                errorText = message
                return false
            }
            descriptor = PluginManagementDescriptor(json: output)
            if case .string(let message)? = output["message"] {
                infoText = message
            }
            return true
        } catch {
            errorText = "操作失败（类别 \(DeclarativeSettingsErrorCategory.token(for: error).rawValue)）"
            return false
        }
    }

    /// 供条目编辑器使用：成功返回 nil，失败返回错误文案（在弹窗/内联卡内展示）。
    func performReportingError(_ request: PluginManagementRequest, budgetMs: Int64 = 30_000) async -> String? {
        let ok = await perform(request, budgetMs: budgetMs)
        return ok ? nil : (errorText ?? "保存失败")
    }
}

/// 插件管理区：describe 加载 → 通用渲染；变更操作回传刷新后描述。
/// 单列模板（全部插件共用，不按插件身份分支）：状态（带比例者为额度进度卡，
/// 其余为状态行）→ 声明式表单（外层传入）→ 快捷键 → 操作 → 危险操作区
/// （destructive 动作自动沉底红卡）→ 数据列表（单条可更新列表内联编辑，
/// 其余走条目编辑器）。一切变更经同一命令回插件进程执行并以返回描述刷新
/// 共享模型。本视图不内置任何插件业务知识，凭据类数据不在协议内。
struct HostPluginManagementView<Forms: View>: View {
    let platform: ProductionPluginPlatform
    let pluginID: PluginID
    let commandID: CommandID
    var isAvailable: Bool
    /// 插件自有设置命令（状态项 opensSettings 的「去配置」入口；nil 时不渲染）。
    var opensSettingsCommandID: CommandID?
    @ViewBuilder let forms: () -> Forms

    @State private var model: HostPluginManagementModel

    init(
        platform: ProductionPluginPlatform,
        pluginID: PluginID,
        commandID: CommandID,
        isAvailable: Bool,
        opensSettingsCommandID: CommandID? = nil,
        @ViewBuilder forms: @escaping () -> Forms
    ) {
        self.platform = platform
        self.pluginID = pluginID
        self.commandID = commandID
        self.isAvailable = isAvailable
        self.opensSettingsCommandID = opensSettingsCommandID
        self.forms = forms
        _model = State(initialValue: HostPluginManagementModel(
            platform: platform, pluginID: pluginID, commandID: commandID, isAvailable: isAvailable
        ))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsDesignMetrics.sectionSpacing) {
            if !isAvailable {
                Text("先在插件管理中启用并启动此插件，即可在此管理其状态、操作与列表。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let descriptor = model.descriptor {
                statusSection(descriptor)
                forms()
                inlineListsColumn(descriptor)
                hotkeysSection(descriptor)
                managementCardsColumn(descriptor)
            } else if let loadFailedCategory = model.loadFailedCategory {
                HStack(spacing: 8) {
                    Text("插件管理不可用（类别 \(loadFailedCategory)）")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Button("重试") { Task { await model.reload() } }
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在加载插件管理…").foregroundStyle(.secondary)
                }
            }
            if let errorText = model.errorText {
                Text(errorText).font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let infoText = model.infoText {
                Text(infoText).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task { await model.reloadIfNeeded() }
        .onChange(of: isAvailable) { _, available in
            model.isAvailable = available
            if available { Task { await model.reload() } }
        }
        .onChange(of: commandID) { _, newID in
            model.commandID = newID
            model.resetForCommandChange()
            Task { await model.reload() }
        }
        .confirmationDialog(
            model.pendingAction?.title ?? "确认操作",
            isPresented: Binding(
                get: { model.pendingAction != nil },
                set: { if !$0 { model.pendingAction = nil } }),
            presenting: model.pendingAction
        ) { action in
            Button(action.destructive ? "确认执行" : "执行", role: action.destructive ? .destructive : nil) {
                model.pendingAction = nil
                Task { await model.perform(.action(action.key), budgetMs: 600_000) }
            }
            Button("取消", role: .cancel) { model.pendingAction = nil }
        } message: { action in
            Text(Self.confirmationMessage(for: action))
        }
        .confirmationDialog(
            "删除「\(model.pendingDeleteTitle)」？",
            isPresented: Binding(
                get: { model.pendingDeleteItem != nil },
                set: { if !$0 { model.pendingDeleteItem = nil } })
        ) {
            Button("删除", role: .destructive) {
                guard let listID = model.pendingDeleteListID, let item = model.pendingDeleteItem else { return }
                model.pendingDeleteItem = nil
                Task { await model.perform(.remove(list: listID, itemID: item.id)) }
            }
            Button("取消", role: .cancel) { model.pendingDeleteItem = nil }
        } message: {
            Text("删除后不可恢复。")
        }
        .sheet(item: Binding(get: { model.editing }, set: { model.editing = $0 })) { context in
            HostManagementItemEditorView(list: context.list, item: context.item) { values in
                await model.performReportingError(
                    .upsert(list: context.list.key, itemID: context.item?.id, values: values)
                )
            }
        }
    }

    /// 确认文案：插件可选 confirmationMessage 优先；破坏性动作默认补后果一句。
    private static func confirmationMessage(for action: PluginSDK.PluginManagementAction) -> String {
        if let message = action.confirmationMessage, !message.isEmpty {
            return message
        }
        return action.destructive
            ? "确定要执行「\(action.title)」吗？此操作不可恢复。"
            : "确定要执行「\(action.title)」吗？"
    }

    /// 状态分区：设备/服务状态行与额度进度瓦片合并在一张卡内
    /// （通用紧凑卡头 + 细分隔线）；带比例（fraction/fractions）的状态项渲染为
    /// 紧凑额度瓦片，其余渲染为「标签：值」行，opensSettings 项行尾附「去配置…」入口。
    @ViewBuilder
    private func statusSection(_ descriptor: PluginManagementDescriptor) -> some View {
        let quotaItems = descriptor.status.filter(Self.isQuotaItem)
        let plainItems = descriptor.status.filter { !Self.isQuotaItem($0) }
        if !quotaItems.isEmpty || !plainItems.isEmpty {
            SettingsDesignSectionCard(title: "状态") {
                VStack(alignment: .leading, spacing: 6) {
                    if !plainItems.isEmpty {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(plainItems.enumerated()), id: \.element.key) { index, item in
                                HStack(spacing: 8) {
                                    Text(item.label)
                                        .font(.system(size: 13, weight: .medium))
                                    Spacer(minLength: 8)
                                    if item.opensSettings, let opensSettingsCommandID {
                                        Button("去配置…") {
                                            Task { await model.openPluginSettings(commandID: opensSettingsCommandID) }
                                        }
                                        .controlSize(.small)
                                        .disabled(model.isBusy)
                                        .help("在插件窗口中配置（凭据不经过宿主页）")
                                    }
                                    SettingsDesignStatusDot(text: item.value)
                                    Text(item.value)
                                        .font(.system(size: 13, weight: .semibold))
                                        .lineLimit(2)
                                }
                                .padding(.vertical, 3)
                                if index < plainItems.count - 1 { Divider().opacity(0.5) }
                            }
                        }
                    }
                    if !plainItems.isEmpty && !quotaItems.isEmpty {
                        Divider().opacity(0.5).padding(.vertical, 2)
                    }
                    if !quotaItems.isEmpty {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 210), spacing: 8)],
                            alignment: .leading,
                            spacing: 8
                        ) {
                            ForEach(quotaItems) { item in
                                SettingsDesignQuotaCard(
                                    iconLabel: item.iconLabel,
                                    title: item.label,
                                    value: item.value,
                                    fraction: item.fraction,
                                    fractions: item.fractions,
                                    fractionLabels: item.fractionLabels,
                                    fractionResetTexts: item.fractionResetTexts
                                )
                            }
                        }
                    }
                }
            }
            .id("mgmt-status")
        }
    }

    private static func isQuotaItem(_ item: PluginManagementStatusItem) -> Bool {
        if item.fraction != nil { return true }
        return item.fractions?.contains { $0 >= 0 } == true
    }

    /// 快捷键卡（管理描述符声明的热键录制项）。
    @ViewBuilder
    private func hotkeysSection(_ descriptor: PluginManagementDescriptor) -> some View {
        if !descriptor.hotkeys.isEmpty {
            SettingsDesignSectionCard(title: "快捷键") {
                ForEach(descriptor.hotkeys) { hotkey in
                    HStack(spacing: 8) {
                        Text(hotkey.title)
                            .font(.system(size: 13, weight: .medium))
                        Spacer(minLength: 8)
                        HostKeyRecorderView(
                            kind: hotkey.kind,
                            label: hotkey.label.isEmpty ? nil : hotkey.label,
                            isEnabled: !model.isBusy
                        ) { value in
                            Task { await model.perform(.setHotkey(id: hotkey.key, value: value)) }
                        }
                        if model.valueIsSet(hotkey.value) {
                            Button {
                                Task { await model.perform(.setHotkey(id: hotkey.key, value: nil)) }
                            } label: {
                                Image(systemName: "xmark.circle")
                            }
                            .buttonStyle(.plain)
                            .disabled(model.isBusy)
                            .help("清除快捷键")
                        }
                    }
                }
            }
            .id("mgmt-hotkeys")
        }
    }

    @ViewBuilder
    private func actionRows(_ actions: [PluginSDK.PluginManagementAction]) -> some View {
        ForEach(Array(actions.enumerated()), id: \.element.key) { index, action in
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(action.title)
                        .font(.callout)
                        .foregroundStyle(action.destructive ? Color.red : Color.primary)
                    Spacer(minLength: 8)
                    Button("执行", role: action.destructive ? .destructive : nil) {
                        if action.destructive || action.needsConfirmation {
                            model.pendingAction = action
                        } else {
                            Task { await model.perform(.action(action.key), budgetMs: 600_000) }
                        }
                    }
                    .controlSize(.small)
                    .disabled(model.isBusy || action.isEnabled == false)
                }
                if action.isEnabled == false, let reason = action.disabledReason, !reason.isEmpty {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if index < actions.count - 1 { Divider().opacity(0.5) }
        }
    }

    /// 单值设置类列表（单条目、仅可更新）：紧贴声明式表单下方呈现，
    /// 比如剪贴板的「保留内容类型」跟随通用设置。
    @ViewBuilder
    private func inlineListsColumn(_ descriptor: PluginManagementDescriptor) -> some View {
        let lists = descriptor.lists.filter { Self.isInlineList($0) && !$0.items.isEmpty }
        if !lists.isEmpty {
            VStack(alignment: .leading, spacing: SettingsDesignMetrics.sectionSpacing) {
                ForEach(lists) { list in
                    if let item = list.items.first {
                        inlineListSection(list, item: item)
                    }
                }
            }
        }
    }

    /// 列表与操作区：空且不可新建的列表隐藏；短列表与操作卡一起自适应双列
    /// 排版（窄窗回落单列），长/可排序列表保持整宽纵向。
    @ViewBuilder
    private func managementCardsColumn(_ descriptor: PluginManagementDescriptor) -> some View {
        let visible = descriptor.lists.filter {
            !Self.isInlineList($0) && (!$0.items.isEmpty || $0.canCreate)
        }
        let normalActions = descriptor.actions.filter { !$0.destructive }
        let destructiveActions = descriptor.actions.filter(\.destructive)
        let actionCardCount = (normalActions.isEmpty ? 0 : 1) + (destructiveActions.isEmpty ? 0 : 1)
        let usesGrid = visible.count + actionCardCount >= 2
            && visible.allSatisfy { $0.items.count <= 8 && !$0.canMove }
        if usesGrid {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 300), spacing: SettingsDesignMetrics.sectionSpacing, alignment: .top)],
                alignment: .leading,
                spacing: SettingsDesignMetrics.sectionSpacing
            ) {
                ForEach(visible) { list in
                    listCard(list)
                }
                if !normalActions.isEmpty {
                    SettingsDesignSectionCard(title: "操作") {
                        actionRows(normalActions)
                    }
                    .id("mgmt-actions")
                }
                if !destructiveActions.isEmpty {
                    SettingsDesignSectionCard(title: "清除与危险操作", isDanger: true) {
                        actionRows(destructiveActions)
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: SettingsDesignMetrics.sectionSpacing) {
                ForEach(visible) { list in
                    listCard(list)
                }
                if !normalActions.isEmpty {
                    SettingsDesignSectionCard(title: "操作") {
                        actionRows(normalActions)
                    }
                    .id("mgmt-actions")
                }
                if !destructiveActions.isEmpty {
                    SettingsDesignSectionCard(title: "清除与危险操作", isDanger: true) {
                        actionRows(destructiveActions)
                    }
                }
            }
        }
    }

    private static func isInlineList(_ list: PluginManagementList) -> Bool {
        list.items.count == 1 && !list.canCreate && !list.canDelete && list.canUpdate
    }

    @ViewBuilder
    private func listCard(_ list: PluginManagementList) -> some View {
        if Self.isInlineList(list), let item = list.items.first {
            inlineListSection(list, item: item)
        } else {
            listSection(list)
        }
    }

    @ViewBuilder
    private func inlineListSection(_ list: PluginManagementList, item: PluginManagementItem) -> some View {
        InlineManagementListEditor(list: list, item: item) { values in
            await model.performReportingError(
                .upsert(list: list.key, itemID: item.id, values: values)
            )
        }
        .id("mgmt-list-\(list.key)")
    }

    @ViewBuilder
    private func listSection(_ list: PluginManagementList) -> some View {
        let displayed = model.filteredItems(list)
        let query = (model.searchTexts[list.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // 单条目伪列表（不可增删，仅编辑那一条）标题不带计数徽标。
        let showsCount = list.items.count != 1 || list.canCreate || list.canDelete
        SettingsDesignSectionCard(
            title: list.title,
            badge: showsCount ? "\(list.items.count)" : nil,
            accessory: {
                if list.canCreate {
                    Button {
                        model.editing = HostPluginManagementModel.ManagementEditorContext(list: list, item: nil)
                    } label: {
                        Label(list.createTitle, systemImage: "plus")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(model.isBusy)
                }
            },
            content: {
            if list.items.count > 7 {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("搜索", text: model.bindingForSearch(list.key))
                        .textFieldStyle(.plain)
                        .accessibilityLabel("搜索\(list.title)")
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    Color(nsColor: .textBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.4), lineWidth: 0.5)
                }
            }
            if list.items.isEmpty {
                VStack(spacing: 4) {
                    Image(systemName: "tray")
                        .font(.system(size: 15))
                        .foregroundStyle(.tertiary)
                    Text(list.emptyText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            } else if displayed.isEmpty {
                Text("没有匹配「\(query)」的条目")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(displayed.enumerated()), id: \.element.id) { index, item in
                        ManagementItemRow(
                            title: model.rowTitle(list: list, item: item),
                            subtitle: model.rowSubtitle(list: list, item: item),
                            urlValue: model.urlText(list: list, item: item),
                            canUpdate: list.canUpdate,
                            canMove: list.canMove,
                            canDelete: list.canDelete,
                            deleteTitle: list.deleteTitle,
                            isBusy: model.isBusy,
                            onEdit: { model.editing = HostPluginManagementModel.ManagementEditorContext(list: list, item: item) },
                            onDelete: {
                                model.pendingDeleteListID = list.key
                                model.pendingDeleteItem = item
                                model.pendingDeleteTitle = model.rowTitle(list: list, item: item)
                            },
                            onMove: { direction in
                                Task { await model.perform(.move(list: list.key, itemID: item.id, direction: direction)) }
                            }
                        )
                        if index < displayed.count - 1 {
                            Divider().opacity(0.4).padding(.horizontal, 6)
                        }
                    }
                }
            }
            }
        )
        .id("mgmt-list-\(list.key)")
    }
}

// MARK: - 列表条目行

/// 管理列表条目行：标题（中）+ 副题（小字次级）+ 尾随图标操作（编辑/上下移/删除），
/// hover 时行背景微亮。图标按钮均带 help 文本，删除仍走宿主确认对话。
/// 列表声明 urlKey 且值非空时，行尾另有复制链接按钮（纯本地剪贴板动作）。
private struct ManagementItemRow: View {
    let title: String
    let subtitle: String
    /// 链接字段值（nil 表示不渲染复制按钮）。
    var urlValue: String?
    let canUpdate: Bool
    let canMove: Bool
    let canDelete: Bool
    let deleteTitle: String
    let isBusy: Bool
    let onEdit: () -> Void
    let onDelete: () -> Void
    let onMove: (Int) -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
            Spacer(minLength: 8)
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(subtitle)
            }
            if let urlValue {
                iconButton(systemName: "doc.on.doc", help: "复制链接") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(urlValue, forType: .string)
                }
            }
            if canUpdate {
                iconButton(systemName: "pencil", help: "编辑…") { onEdit() }
            }
            if canMove {
                iconButton(systemName: "chevron.up", help: "上移") { onMove(-1) }
                iconButton(systemName: "chevron.down", help: "下移") { onMove(1) }
            }
            if canDelete {
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help(deleteTitle)
                .disabled(isBusy)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            isHovered ? Color.primary.opacity(0.04) : Color.clear,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .onHover { isHovered = $0 }
    }

    private func iconButton(systemName: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .disabled(isBusy)
        .help(help)
    }
}

// MARK: - 值展示格式化

/// 管理字段值 → 展示文本（列表摘要与只读字段共用）。
enum HostManagementValueFormatter {
    static func text(_ value: JSONValue) -> String {
        switch value {
        case .string(let string): return string
        case .bool(let bool): return bool ? "是" : "否"
        case .number(let number):
            if let intValue = number.intValue { return String(Int(intValue)) }
            return String(number.doubleValue)
        case .array(let array):
            return array.map(text).filter { !$0.isEmpty }.joined(separator: "、")
        case .object, .null:
            return ""
        }
    }
}
