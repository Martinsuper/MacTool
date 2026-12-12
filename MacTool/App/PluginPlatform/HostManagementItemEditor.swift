//
// HostManagementItemEditor.swift
// MacTool App · PluginPlatform（应用组装面，不引用任何业务 Controller）
//
// 通用条目编辑组件（自 HostPluginManagementView 拆出以控制单文件长度）：
// 字段编辑区按描述符字段种类通用渲染（sheet 编辑器与内联单条编辑共用），
// visibleWhen 对草稿求值过滤可见字段，保存经回写闭包交宿主操作层执行。
// 本文件属 App 接线层，允许导入 SwiftUI/AppKit 与平台模块。
//

import PluginSDK
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 条目字段编辑组件（sheet 编辑器与内联单条编辑共用）

/// 通用字段编辑区：按字段种类选择控件、visibleWhen 对草稿求值过滤可见字段，
/// 值经 onChange 回传父视图（sheet/内联各自持有保存与校验）。字段类型全集与
/// 控件选择在此一处实现，两种宿主形态（弹窗/内联）不重复发明。
struct ManagementItemFieldsView: View {
    let list: PluginManagementList
    let item: PluginManagementItem?
    var labelWidth: CGFloat = 110
    let onChange: ([String: JSONValue]) -> Void

    @State private var values: [String: JSONValue]
    @State private var pickingApplication = false
    @State private var fieldForPathPicker: String?

    init(
        list: PluginManagementList,
        item: PluginManagementItem?,
        labelWidth: CGFloat = 110,
        onChange: @escaping ([String: JSONValue]) -> Void
    ) {
        self.list = list
        self.item = item
        self.labelWidth = labelWidth
        self.onChange = onChange
        _values = State(initialValue: Self.initialValues(list: list, item: item))
    }

    static func defaultValue(for field: PluginManagementField) -> JSONValue {
        switch field.kind {
        case .bool: return .bool(false)
        case .integer, .number: return .number(.int(0))
        case .enumeration: return field.enumValues.first ?? .null
        case .stringArray: return .array([])
        case .hotkey, .inputChord: return .null
        case .keySpec, .string, .applicationPath: return .string("")
        }
    }

    static func initialValues(list: PluginManagementList, item: PluginManagementItem?) -> [String: JSONValue] {
        var initial: [String: JSONValue] = [:]
        for field in list.fields {
            initial[field.key] = item?.values[field.key] ?? defaultValue(for: field)
        }
        return initial
    }

    /// 当前可见字段（visibleWhen 对草稿求值；无条件恒可见）。
    /// 隐藏字段不参与必填校验，但其值仍随提交原样带出。
    static func visibleFields(list: PluginManagementList, values: [String: JSONValue]) -> [PluginManagementField] {
        list.fields.filter { field in
            guard let condition = field.visibleWhen else { return true }
            return condition.isSatisfied(by: values)
        }
    }

    static func isValid(list: PluginManagementList, values: [String: JSONValue]) -> Bool {
        for field in visibleFields(list: list, values: values) where field.required && !field.readonly {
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

    /// 提交值：只读字段不参与回写，其余字段（含当前不可见）原样提交。
    static func collectedValues(list: PluginManagementList, values: [String: JSONValue]) -> [String: JSONValue] {
        var result: [String: JSONValue] = [:]
        for field in list.fields where !field.readonly {
            if let value = values[field.key] { result[field.key] = value }
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Self.visibleFields(list: list, values: values)) { field in
                fieldRow(field)
            }
        }
        .onAppear { onChange(values) }
        .onChange(of: values) { _, newValues in onChange(newValues) }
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
    }

    @ViewBuilder
    private func fieldRow(_ field: PluginManagementField) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            HStack(spacing: 3) {
                Text(field.title)
                if field.required && !field.readonly {
                    Text("*").foregroundStyle(.red)
                }
            }
            .frame(width: labelWidth, alignment: .leading)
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

/// 通用条目编辑 sheet：字段编辑区（ManagementItemFieldsView）+ 固定底部保存栏；
/// 必填未齐时禁用保存并给出原因。保存回传字段值给宿主操作层。
struct HostManagementItemEditorView: View {
    let list: PluginManagementList
    let item: PluginManagementItem?
    let onSave: @Sendable ([String: JSONValue]) async -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var values: [String: JSONValue]
    @State private var saving = false

    init(list: PluginManagementList, item: PluginManagementItem?, onSave: @escaping @Sendable ([String: JSONValue]) async -> Bool) {
        self.list = list
        self.item = item
        self.onSave = onSave
        _values = State(initialValue: ManagementItemFieldsView.initialValues(list: list, item: item))
    }

    private var isValid: Bool {
        ManagementItemFieldsView.isValid(list: list, values: values)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item == nil ? list.createTitle : "编辑\(list.title)")
                    .font(.headline)
                if item != nil {
                    Text(list.title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            ScrollView {
                ManagementItemFieldsView(list: list, item: item) { newValues in
                    values = newValues
                }
            }
            HStack(spacing: 8) {
                if saving {
                    ProgressView().controlSize(.small)
                    Text("保存中…").font(.caption).foregroundStyle(.secondary)
                } else if !isValid {
                    Text("必填项未齐全")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") {
                    saving = true
                    Task {
                        let success = await onSave(
                            ManagementItemFieldsView.collectedValues(list: list, values: values)
                        )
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
    }
}

/// 内联单条编辑器（单条目可更新列表）：字段直接在卡内编辑，底部还原/保存行；
/// 保存经与 sheet 相同的 upsert 回写并以返回描述刷新。
struct InlineManagementListEditor: View {
    let list: PluginManagementList
    let item: PluginManagementItem
    let onSave: @Sendable ([String: JSONValue]) async -> Bool

    @State private var values: [String: JSONValue]
    @State private var saving = false

    init(
        list: PluginManagementList,
        item: PluginManagementItem,
        onSave: @escaping @Sendable ([String: JSONValue]) async -> Bool
    ) {
        self.list = list
        self.item = item
        self.onSave = onSave
        _values = State(initialValue: ManagementItemFieldsView.initialValues(list: list, item: item))
    }

    private var initialValues: [String: JSONValue] {
        ManagementItemFieldsView.initialValues(list: list, item: item)
    }

    private var isValid: Bool {
        ManagementItemFieldsView.isValid(list: list, values: values)
    }

    private var isDirty: Bool {
        values != initialValues
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ManagementItemFieldsView(list: list, item: item, labelWidth: 140) { newValues in
                values = newValues
            }
            HStack(spacing: 8) {
                if saving {
                    ProgressView().controlSize(.small)
                    Text("保存中…").font(.caption).foregroundStyle(.secondary)
                } else if !isValid {
                    Text("必填项未齐全")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("还原") { values = initialValues }
                    .controlSize(.small)
                    .disabled(saving || !isDirty)
                Button("保存") {
                    saving = true
                    Task {
                        _ = await onSave(
                            ManagementItemFieldsView.collectedValues(list: list, values: values)
                        )
                        saving = false
                    }
                }
                .controlSize(.small)
                .disabled(saving || !isValid || !isDirty)
            }
        }
    }
}
