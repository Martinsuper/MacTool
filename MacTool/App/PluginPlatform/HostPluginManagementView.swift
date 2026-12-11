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

// MARK: - 管理区视图

/// 插件管理区：describe 加载 → 通用渲染；变更操作回传刷新后描述。
struct HostPluginManagementView: View {
    let platform: ProductionPluginPlatform
    let pluginID: PluginID
    let commandID: CommandID
    var isAvailable: Bool
    /// 外层详情滚动代理（分节索引跳转用；nil 时不渲染索引行）。
    var scrollProxy: ScrollViewProxy? = nil

    /// 长列表搜索文本（按列表 key 隔离）。
    @State private var searchTexts: [String: String] = [:]

    @State private var descriptor: PluginManagementDescriptor?
    @State private var isLoading = false
    @State private var loadFailedCategory: String?
    @State private var isBusy = false
    @State private var infoText: String?
    @State private var errorText: String?
    @State private var pendingAction: PluginSDK.PluginManagementAction?
    @State private var pendingDeleteListID: String?
    @State private var pendingDeleteItem: PluginManagementItem?
    @State private var pendingDeleteTitle = ""
    @State private var editing: ManagementEditorContext?

    private struct ManagementEditorContext: Identifiable {
        let list: PluginManagementList
        let item: PluginManagementItem?
        var id: String { "\(list.key):\(item?.id ?? "new")" }
    }

    private var options30s: CallOptions? {
        try? CallOptions(requestedTotalBudgetMs: 30_000)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                SettingsDesignSectionLabel("插件管理")
                Spacer()
                if descriptor != nil {
                    Button {
                        Task { await reload() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .disabled(isBusy || isLoading)
                    .help("刷新")
                }
            }
            if !isAvailable {
                Text("先在插件管理中启用并启动此插件，即可在此管理其状态、操作与列表。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let descriptor {
                content(descriptor)
            } else if let loadFailedCategory {
                HStack(spacing: 8) {
                    Text("插件管理不可用（类别 \(loadFailedCategory)）")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Button("重试") { Task { await reload() } }
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在加载插件管理…").foregroundStyle(.secondary)
                }
            }
            if let errorText {
                Text(errorText).font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let infoText {
                Text(infoText).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task { await reloadIfNeeded() }
        .onChange(of: isAvailable) { _, available in
            if available { Task { await reload() } }
        }
        .onChange(of: commandID) { _, _ in
            descriptor = nil
            loadFailedCategory = nil
            errorText = nil
            infoText = nil
            Task { await reload() }
        }
        .confirmationDialog(
            pendingAction?.title ?? "确认操作",
            isPresented: Binding(
                get: { pendingAction != nil },
                set: { if !$0 { pendingAction = nil } }),
            presenting: pendingAction
        ) { action in
            Button(action.destructive ? "确认执行" : "执行", role: action.destructive ? .destructive : nil) {
                pendingAction = nil
                Task { await perform(.action(action.key), budgetMs: 600_000) }
            }
            Button("取消", role: .cancel) { pendingAction = nil }
        } message: { action in
            Text("确定要执行「\(action.title)」吗？")
        }
        .confirmationDialog(
            "删除「\(pendingDeleteTitle)」？",
            isPresented: Binding(
                get: { pendingDeleteItem != nil },
                set: { if !$0 { pendingDeleteItem = nil } })
        ) {
            Button("删除", role: .destructive) {
                guard let listID = pendingDeleteListID, let item = pendingDeleteItem else { return }
                pendingDeleteItem = nil
                Task { await perform(.remove(list: listID, itemID: item.id)) }
            }
            Button("取消", role: .cancel) { pendingDeleteItem = nil }
        } message: {
            Text("删除后不可恢复。")
        }
        .sheet(item: $editing) { context in
            HostManagementItemEditorView(list: context.list, item: context.item) { values in
                await perform(
                    .upsert(list: context.list.key, itemID: context.item?.id, values: values)
                )
            }
        }
    }

    /// 分节索引锚点（与下方各区 .id 约定一致）：状态/操作/快捷键/各列表。
    private func sectionAnchors(_ descriptor: PluginManagementDescriptor) -> [(title: String, anchor: String)] {
        var anchors: [(title: String, anchor: String)] = []
        if !descriptor.status.isEmpty { anchors.append(("状态", "mgmt-status")) }
        if !descriptor.actions.isEmpty { anchors.append(("操作", "mgmt-actions")) }
        if !descriptor.hotkeys.isEmpty { anchors.append(("快捷键", "mgmt-hotkeys")) }
        for list in descriptor.lists {
            anchors.append((list.title, "mgmt-list-\(list.key)"))
        }
        return anchors
    }

    @ViewBuilder
    private func content(_ descriptor: PluginManagementDescriptor) -> some View {
        let anchors = sectionAnchors(descriptor)
        if let scrollProxy, anchors.count > 1 {
            HStack(spacing: 6) {
                ForEach(anchors, id: \.anchor) { anchor in
                    Button(anchor.title) {
                        withAnimation { scrollProxy.scrollTo(anchor.anchor, anchor: .top) }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Color(nsColor: .controlBackgroundColor),
                        in: Capsule()
                    )
                    .overlay {
                        Capsule().strokeBorder(Color(nsColor: .separatorColor).opacity(0.3), lineWidth: 0.5)
                    }
                    .controlSize(.small)
                }
            }
        }
        if !descriptor.status.isEmpty {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 110), spacing: 8)],
                alignment: .leading,
                spacing: 8
            ) {
                ForEach(descriptor.status) { row in
                    SettingsDesignStatCard(label: row.label, value: row.value)
                }
            }
            .id("mgmt-status")
        }
        if !descriptor.actions.isEmpty {
            SettingsDesignSectionCard(title: "操作") {
                ForEach(Array(descriptor.actions.enumerated()), id: \.element.key) { index, action in
                    HStack(spacing: 8) {
                        Text(action.title)
                            .font(.callout)
                            .foregroundStyle(action.destructive ? Color.red : Color.primary)
                        Spacer(minLength: 8)
                        Button("执行", role: action.destructive ? .destructive : nil) {
                            if action.destructive || action.needsConfirmation {
                                pendingAction = action
                            } else {
                                Task { await perform(.action(action.key), budgetMs: 600_000) }
                            }
                        }
                        .controlSize(.small)
                        .disabled(isBusy)
                    }
                    if index < descriptor.actions.count - 1 { Divider().opacity(0.5) }
                }
            }
            .id("mgmt-actions")
        }
        if !descriptor.hotkeys.isEmpty {
            SettingsDesignSectionCard(title: "快捷键") {
                ForEach(descriptor.hotkeys) { hotkey in
                    HStack(spacing: 8) {
                        Text(hotkey.title)
                        Spacer(minLength: 8)
                        HostKeyRecorderView(
                            kind: hotkey.kind,
                            label: hotkey.label.isEmpty ? nil : hotkey.label,
                            isEnabled: !isBusy
                        ) { value in
                            Task { await perform(.setHotkey(id: hotkey.key, value: value)) }
                        }
                        if valueIsSet(hotkey.value) {
                            Button {
                                Task { await perform(.setHotkey(id: hotkey.key, value: nil)) }
                            } label: {
                                Image(systemName: "xmark.circle")
                            }
                            .buttonStyle(.plain)
                            .disabled(isBusy)
                            .help("清除快捷键")
                        }
                    }
                }
            }
            .id("mgmt-hotkeys")
        }
        ForEach(descriptor.lists) { list in
            listSection(list)
        }
    }

    /// 长列表搜索过滤：条目数超阈值才显示搜索框；按标题/副题/字段文本包含匹配。
    private func filteredItems(_ list: PluginManagementList) -> [PluginManagementItem] {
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
    private func listSection(_ list: PluginManagementList) -> some View {
        let displayed = filteredItems(list)
        let query = (searchTexts[list.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // 单条目伪列表（不可增删，仅编辑那一条）标题不带「（1）」计数。
        let showsCount = list.items.count != 1 || list.canCreate || list.canDelete
        let sectionTitle = showsCount ? "\(list.title)（\(list.items.count)）" : list.title
        SettingsDesignSectionCard(title: sectionTitle) {
            if list.canCreate || list.items.count > 7 {
                HStack(spacing: 8) {
                    if list.items.count > 7 {
                        HStack(spacing: 4) {
                            Image(systemName: "magnifyingglass")
                                .foregroundStyle(.secondary)
                            TextField("搜索", text: bindingForSearch(list.key))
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
                    Spacer(minLength: 8)
                    if list.canCreate {
                        Button {
                            editing = ManagementEditorContext(list: list, item: nil)
                        } label: {
                            Label(list.createTitle, systemImage: "plus")
                        }
                        .controlSize(.small)
                        .disabled(isBusy)
                    }
                }
            }
            if list.items.isEmpty {
                Text(list.emptyText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if displayed.isEmpty {
                Text("没有匹配「\(query)」的条目")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(displayed) { item in
                        ManagementItemRow(
                            title: rowTitle(list: list, item: item),
                            subtitle: rowSubtitle(list: list, item: item),
                            urlValue: urlText(list: list, item: item),
                            canUpdate: list.canUpdate,
                            canMove: list.canMove,
                            canDelete: list.canDelete,
                            deleteTitle: list.deleteTitle,
                            isBusy: isBusy,
                            onEdit: { editing = ManagementEditorContext(list: list, item: item) },
                            onDelete: {
                                pendingDeleteListID = list.key
                                pendingDeleteItem = item
                                pendingDeleteTitle = rowTitle(list: list, item: item)
                            },
                            onMove: { direction in
                                Task { await perform(.move(list: list.key, itemID: item.id, direction: direction)) }
                            }
                        )
                    }
                }
            }
        }
        .id("mgmt-list-\(list.key)")
    }

    /// 列表声明的链接字段值（非空字符串才渲染复制按钮）。
    private func urlText(list: PluginManagementList, item: PluginManagementItem) -> String? {
        guard let key = list.urlKey,
              case .string(let text)? = item.values[key], !text.isEmpty else { return nil }
        return text
    }

    private func bindingForSearch(_ listKey: String) -> Binding<String> {
        Binding(
            get: { searchTexts[listKey] ?? "" },
            set: { searchTexts[listKey] = $0 }
        )
    }

    private func rowTitle(list: PluginManagementList, item: PluginManagementItem) -> String {
        let keys = list.summaryKeys.isEmpty ? list.fields.map(\.key) : list.summaryKeys
        for key in keys {
            let text = displayText(list: list, key: key, value: item.values[key])
            if !text.isEmpty { return text }
        }
        return item.id
    }

    private func rowSubtitle(list: PluginManagementList, item: PluginManagementItem) -> String {
        let keys = list.summaryKeys.isEmpty ? list.fields.map(\.key) : list.summaryKeys
        let texts = keys.dropFirst().map {
            displayText(list: list, key: $0, value: item.values[$0])
        }.filter { !$0.isEmpty }
        return texts.prefix(2).joined(separator: " · ")
    }

    private func displayText(list: PluginManagementList, key: String, value: JSONValue?) -> String {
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

    private func valueIsSet(_ value: JSONValue) -> Bool {
        if case .null = value { return false }
        return true
    }

    // MARK: - 命令执行

    private func reloadIfNeeded() async {
        guard isAvailable, descriptor == nil, !isLoading else { return }
        await reload()
    }

    private func reload() async {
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
    private func perform(_ request: PluginManagementRequest, budgetMs: Int64 = 30_000) async -> Bool {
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
}

// MARK: - 列表条目行

/// 管理列表条目行：标题（中）+ 副题（小字次级）+ 尾随图标操作（编辑/上下移/删除），
/// hover 时行背景微亮。图标按钮均带 help 文本，删除仍走宿主确认对话。
/// 列表声明 urlKey 且值非空时，行尾另有复制链接按钮（纯本地剪贴板动作）。
private struct ManagementItemRow: View {
    let title: String
    let subtitle: String
    /// 链接字段值（nil 表示不渲染复制按钮）。
    var urlValue: String? = nil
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
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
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
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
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

// MARK: - 条目编辑器

/// 通用条目编辑表单：字段种类决定控件，保存回传字段值给宿主操作层。
private struct HostManagementItemEditorView: View {
    let list: PluginManagementList
    let item: PluginManagementItem?
    let onSave: @Sendable ([String: JSONValue]) async -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var values: [String: JSONValue] = [:]
    @State private var pickingApplication = false
    @State private var fieldForPathPicker: String?
    @State private var saving = false

    init(list: PluginManagementList, item: PluginManagementItem?, onSave: @escaping @Sendable ([String: JSONValue]) async -> Bool) {
        self.list = list
        self.item = item
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(item == nil ? list.createTitle : "编辑条目")
                .font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(visibleFields) { field in
                        fieldRow(field)
                    }
                }
            }
            HStack {
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("保存") {
                    saving = true
                    Task {
                        let success = await onSave(collectedValues())
                        saving = false
                        if success { dismiss() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(saving || !isValid)
            }
        }
        .padding(16)
        .frame(width: 500, height: 440)
        .fileImporter(
            isPresented: $pickingApplication,
            allowedContentTypes: [.applicationBundle],
            allowsMultipleSelection: false
        ) { result in
            if case let .success(urls) = result, let url = urls.first, let fieldForPathPicker {
                values[fieldForPathPicker] = .string(url.path)
            }
            fieldForPathPicker = nil
        }
        .onAppear {
            var initial: [String: JSONValue] = [:]
            for field in list.fields {
                initial[field.key] = item?.values[field.key] ?? defaultValue(for: field)
            }
            values = initial
        }
    }

    private func defaultValue(for field: PluginManagementField) -> JSONValue {
        switch field.kind {
        case .bool: return .bool(false)
        case .integer, .number: return .number(.int(0))
        case .enumeration: return field.enumValues.first ?? .null
        case .stringArray: return .array([])
        case .hotkey, .inputChord: return .null
        case .keySpec, .string, .applicationPath: return .string("")
        }
    }

    /// 当前可见字段（visibleWhen 对编辑草稿求值；无条件恒可见）。
    /// 隐藏字段不参与必填校验，但其值仍随 collectedValues 原样提交。
    private var visibleFields: [PluginManagementField] {
        list.fields.filter { field in
            guard let condition = field.visibleWhen else { return true }
            return condition.isSatisfied(by: values)
        }
    }

    private var isValid: Bool {
        for field in visibleFields where field.required && !field.readonly {
            switch field.kind {
            case .string, .keySpec, .applicationPath:
                if case .string(let s)? = values[field.key], !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    continue
                }
                return false
            case .stringArray:
                if case .array(let items)? = values[field.key], !items.isEmpty { continue }
                return false
            case .hotkey, .inputChord:
                if case .object? = values[field.key] { continue }
                return false
            default:
                continue
            }
        }
        return true
    }

    private func collectedValues() -> [String: JSONValue] {
        var result: [String: JSONValue] = [:]
        for field in list.fields where !field.readonly {
            if let value = values[field.key] { result[field.key] = value }
        }
        return result
    }

    @ViewBuilder
    private func fieldRow(_ field: PluginManagementField) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(field.title)
                .frame(width: 110, alignment: .leading)
            if field.readonly {
                Text(HostManagementValueFormatter.text(values[field.key] ?? .null))
                    .textSelection(.enabled)
            } else {
                editor(for: field)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder
    private func editor(for field: PluginManagementField) -> some View {
        switch field.kind {
        case .string:
            TextField("", text: stringBinding(field.key))
                .textFieldStyle(.roundedBorder)
        case .applicationPath:
            HStack(spacing: 6) {
                TextField("", text: stringBinding(field.key))
                    .textFieldStyle(.roundedBorder)
                Button("选择应用…") {
                    fieldForPathPicker = field.key
                    pickingApplication = true
                }
            }
        case .bool:
            Toggle("", isOn: boolBinding(field.key))
                .toggleStyle(.switch)
                .labelsHidden()
        case .integer, .number:
            HStack(spacing: 6) {
                TextField("", text: numberBinding(field.key, integer: field.kind == .integer))
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 120)
                Stepper("", onIncrement: { bump(field, by: 1) }, onDecrement: { bump(field, by: -1) })
                    .labelsHidden()
            }
        case .enumeration:
            // 选项数 ≤4 用分段控件（短词枚举一目了然），其余保留菜单选择器；
            // 分段与菜单共用同一绑定，回写口径一致。
            if field.enumValues.count <= 4 {
                Picker("", selection: enumBinding(field)) {
                    ForEach(Array(field.enumValues.enumerated()), id: \.offset) { _, value in
                        Text(enumTitle(field: field, value: value)).tag(value)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 300, alignment: .leading)
            } else {
                Picker("", selection: enumBinding(field)) {
                    ForEach(Array(field.enumValues.enumerated()), id: \.offset) { _, value in
                        Text(enumTitle(field: field, value: value)).tag(value)
                    }
                }
                .labelsHidden()
                .frame(width: 220)
            }
        case .stringArray:
            TextField("每行一项", text: stringArrayBinding(field.key), axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(3...8)
        case .hotkey, .inputChord, .keySpec:
            HStack(spacing: 6) {
                HostKeyRecorderView(kind: field.kind.rawValue, label: recorderLabel(field)) { value in
                    values[field.key] = value
                }
                let current = values[field.key]
                if let current, case .null = current {} else if current != nil, case .object? = current {
                    Button {
                        values[field.key] = .null
                    } label: { Image(systemName: "xmark.circle") }
                    .buttonStyle(.plain)
                    .help("清除快捷键")
                }
                if field.kind == .keySpec, case .string(let spec)? = values[field.key], !spec.isEmpty {
                    Button {
                        values[field.key] = .string("")
                    } label: { Image(systemName: "xmark.circle") }
                    .buttonStyle(.plain)
                    .help("清除快捷键")
                }
            }
        }
    }

    private func recorderLabel(_ field: PluginManagementField) -> String? {
        guard let value = values[field.key] else { return nil }
        let text = HostKeyRecorderView.label(for: field.kind.rawValue, value: value)
        return text.isEmpty ? nil : text
    }

    private func enumTitle(field: PluginManagementField, value: JSONValue) -> String {
        let key: String?
        switch value {
        case .string(let raw): key = raw
        case .number(let number): key = number.intValue.map { String(Int($0)) } ?? String(number.doubleValue)
        case .bool(let bool): key = bool ? "true" : "false"
        default: key = nil
        }
        if let key, let title = field.enumTitles[key] { return title }
        return HostManagementValueFormatter.text(value)
    }

    // MARK: 绑定桥

    private func stringBinding(_ key: String) -> Binding<String> {
        Binding(
            get: { if case .string(let s)? = values[key] { return s }; return "" },
            set: { values[key] = .string($0) }
        )
    }

    private func boolBinding(_ key: String) -> Binding<Bool> {
        Binding(
            get: { if case .bool(let b)? = values[key] { return b }; return false },
            set: { values[key] = .bool($0) }
        )
    }

    private func numberBinding(_ key: String, integer: Bool) -> Binding<String> {
        Binding(
            get: {
                guard case .number(let n)? = values[key] else { return "" }
                if integer, let i = n.intValue { return String(Int(i)) }
                return String(n.doubleValue)
            },
            set: { text in
                if integer, let i = Int64(text) {
                    values[key] = .number(.int(i))
                } else if let d = Double(text), let number = try? JSONNumber(d) {
                    values[key] = .number(number)
                }
            }
        )
    }

    private func bump(_ field: PluginManagementField, by direction: Int) {
        let current: Double
        if case .number(let n)? = values[field.key] { current = n.doubleValue } else { current = 0 }
        let stepped = current + Double(direction) * (field.kind == .integer ? 1 : 0.1)
        let rounded = field.kind == .integer ? stepped.rounded() : (stepped * 100).rounded() / 100
        if field.kind == .integer {
            values[field.key] = .number(.int(Int64(rounded)))
        } else if let number = try? JSONNumber(rounded) {
            values[field.key] = .number(number)
        }
    }

    private func enumBinding(_ field: PluginManagementField) -> Binding<JSONValue> {
        Binding(
            get: { values[field.key] ?? field.enumValues.first ?? .null },
            set: { values[field.key] = $0 }
        )
    }

    private func stringArrayBinding(_ key: String) -> Binding<String> {
        Binding(
            get: {
                guard case .array(let items)? = values[key] else { return "" }
                return items.map { HostManagementValueFormatter.text($0) }.joined(separator: "\n")
            },
            set: { text in
                let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                values[key] = .array(lines.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.map { .string($0) })
            }
        )
    }
}

// MARK: - 热键录制器

/// 宿主侧快捷键录制：按键（与鼠标侧键）捕获后按 kind 编码回传。
/// - hotkey：{key, modifiers 碳键码}
/// - inputChord：{key:{type,code}, modifiers CGEventFlags 原值}
/// - keySpec：字符串（ctrl+alt+shift+cmd 序在前，键名在后）
private struct HostKeyRecorderView: View {
    let kind: String
    var label: String?
    var isEnabled = true
    let onCapture: (JSONValue) -> Void

    @State private var listening = false
    @State private var monitor: Any?

    var body: some View {
        Button(listening ? "按下快捷键…" : (label?.isEmpty == false ? label! : "录制快捷键")) {
            if listening {
                stop()
            } else {
                start()
            }
        }
        .disabled(!isEnabled)
        .onDisappear { stop() }
    }

    private func start() {
        stop()
        listening = true
        var mask: NSEvent.EventTypeMask = [.keyDown, .flagsChanged]
        if kind == "inputChord" {
            mask.formUnion([.rightMouseDown, .otherMouseDown])
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            handle(event)
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        listening = false
    }

    private func finish(_ value: JSONValue?) {
        stop()
        if let value { onCapture(value) }
    }

    private func handle(_ event: NSEvent) {
        switch event.type {
        case .rightMouseDown:
            finish(.object([
                "key": .object(["type": .string("mouse"), "code": .number(.int(1))]),
                "modifiers": .number(.int(Int64(cgModifiers(event.modifierFlags)))),
            ]))
        case .otherMouseDown:
            finish(.object([
                "key": .object(["type": .string("mouse"), "code": .number(.int(Int64(event.buttonNumber)))]),
                "modifiers": .number(.int(Int64(cgModifiers(event.modifierFlags)))),
            ]))
        case .keyDown:
            let plain = event.modifierFlags.intersection([.command, .option, .shift, .control, .function]).isEmpty
            if event.keyCode == 53 && plain {
                finish(nil)
                return
            }
            guard let value = encode(keyCode: UInt32(event.keyCode), flags: event.modifierFlags) else {
                NSSound.beep()
                return
            }
            finish(value)
        default:
            break
        }
    }

    private func encode(keyCode: UInt32, flags: NSEvent.ModifierFlags) -> JSONValue? {
        switch kind {
        case "keySpec":
            guard let spec = Self.keySpec(keyCode: keyCode, flags: flags) else { return nil }
            return .string(spec)
        case "inputChord":
            return .object([
                "key": .object(["type": .string("keyboard"), "code": .number(.int(Int64(keyCode)))]),
                "modifiers": .number(.int(Int64(cgModifiers(flags)))),
            ])
        default: // hotkey
            let modifiers = carbonModifiers(flags)
            let functionKeys: Set<UInt32> = [96, 97, 98, 99, 100, 101, 103, 109, 111, 118, 120, 122]
            guard keyCode <= 127, modifiers != 0 || functionKeys.contains(keyCode) else { return nil }
            return .object([
                "key": .number(.int(Int64(keyCode))),
                "modifiers": .number(.int(Int64(modifiers))),
            ])
        }
    }

    /// 碳键码修饰位（cmdKey 256 / shiftKey 512 / optionKey 2048 / controlKey 4096）。
    private func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var value: UInt32 = 0
        if flags.contains(.command) { value |= 256 }
        if flags.contains(.shift) { value |= 512 }
        if flags.contains(.option) { value |= 2048 }
        if flags.contains(.control) { value |= 4096 }
        return value
    }

    /// CGEventFlags 原值（maskCommand 1<<20 等，与插件 InputChord 口径一致）。
    private func cgModifiers(_ flags: NSEvent.ModifierFlags) -> UInt64 {
        var value: UInt64 = 0
        if flags.contains(.command) { value |= 1 << 20 }
        if flags.contains(.shift) { value |= 1 << 17 }
        if flags.contains(.control) { value |= 1 << 18 }
        if flags.contains(.option) { value |= 1 << 19 }
        if flags.contains(.function) { value |= 1 << 23 }
        return value
    }

    // MARK: 展示标签（编辑器内已保存值）

    static func label(for kind: String, value: JSONValue) -> String {
        switch kind {
        case "keySpec":
            if case .string(let spec) = value { return spec.uppercased() }
            return ""
        case "inputChord":
            guard case .object(let object) = value,
                  case .object(let keyObject)? = object["key"],
                  case .number(let code)? = keyObject["code"],
                  let codeValue = code.intValue else { return "" }
            let type = if case .string(let t)? = keyObject["type"] { t } else { "keyboard" }
            let mods: UInt64 = if case .number(let m)? = object["modifiers"] { UInt64(clamping: m.intValue ?? 0) } else { 0 }
            var symbols = ""
            if mods & (1 << 18) != 0 { symbols += "⌃" }
            if mods & (1 << 19) != 0 { symbols += "⌥" }
            if mods & (1 << 17) != 0 { symbols += "⇧" }
            if mods & (1 << 20) != 0 { symbols += "⌘" }
            if mods & (1 << 23) != 0 { symbols += "Fn " }
            if type == "mouse" { return symbols + "鼠标键 \(Int(codeValue) + 1)" }
            return symbols + keyName(UInt32(codeValue))
        default:
            guard case .object(let object) = value,
                  case .number(let keyNumber)? = object["key"],
                  let keyCode = keyNumber.intValue else { return "" }
            let mods: UInt32 = if case .number(let m)? = object["modifiers"] { UInt32(clamping: m.intValue ?? 0) } else { 0 }
            var symbols = ""
            if mods & 4096 != 0 { symbols += "⌃" }
            if mods & 2048 != 0 { symbols += "⌥" }
            if mods & 512 != 0 { symbols += "⇧" }
            if mods & 256 != 0 { symbols += "⌘" }
            return symbols + keyName(UInt32(keyCode))
        }
    }

    private static func keyName(_ keyCode: UInt32) -> String {
        let labels: [UInt32: String] = [
            0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V", 11: "B",
            12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4",
            22: "6", 23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "O",
            32: "U", 33: "[", 34: "I", 35: "P", 36: "↩", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";",
            42: "\\", 43: ",", 44: "/", 45: "N", 46: "M", 47: ".", 48: "⇥", 49: "空格", 50: "`", 51: "⌫",
            53: "Esc", 96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8", 101: "F9", 103: "F11", 109: "F10",
            111: "F12", 115: "↖", 116: "⇞", 117: "⌦", 118: "F4", 119: "↘", 120: "F2", 121: "⇟",
            122: "F1", 123: "←", 124: "→", 125: "↓", 126: "↑",
        ]
        return labels[keyCode] ?? "键码 \(keyCode)"
    }

    /// keySpec 键名表（与语音插件 KeyCodes 表逆向一致；不支持的键返回 nil）。
    private static func keySpec(keyCode: UInt32, flags: NSEvent.ModifierFlags) -> String? {
        let names: [UInt32: String] = [
            0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x", 8: "c", 9: "v",
            11: "b", 12: "q", 13: "w", 14: "e", 15: "r", 16: "y", 17: "t",
            18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 25: "9", 26: "7",
            28: "8", 29: "0", 31: "o", 32: "u", 34: "i", 35: "p", 36: "enter",
            37: "l", 38: "j", 40: "k", 45: "n", 46: "m", 48: "tab", 49: "space",
            51: "backspace", 53: "escape",
            122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5", 97: "f6",
            98: "f7", 100: "f8", 101: "f9", 109: "f10", 103: "f11", 111: "f12",
        ]
        guard let name = names[keyCode] else { return nil }
        var parts: [String] = []
        if flags.contains(.control) { parts.append("ctrl") }
        if flags.contains(.option) { parts.append("alt") }
        if flags.contains(.shift) { parts.append("shift") }
        if flags.contains(.command) { parts.append("cmd") }
        if flags.contains(.function) { parts.append("fn") }
        parts.append(name)
        return parts.joined(separator: "+")
    }
}
