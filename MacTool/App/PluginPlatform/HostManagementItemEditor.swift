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
import PluginUI
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 条目字段编辑组件（sheet 编辑器与内联单条编辑共用）

/// 通用字段编辑区：按字段种类选择控件、visibleWhen 对草稿求值过滤可见字段，
/// 值经 onChange 回传父视图（sheet/内联各自持有保存与校验）。字段类型全集与
/// 控件选择在此一处实现，两种宿主形态（弹窗/内联）不重复发明。
struct ManagementItemFieldsView: View {
    /// 字段排布：水平标签列（内联紧凑表单）或标签置顶的堆叠布局（弹出编辑器）。
    enum FieldLayout {
        case horizontal
        case stacked
    }

    let list: PluginManagementList
    let item: PluginManagementItem?
    var labelWidth: CGFloat = 130
    /// 布尔字段全部为勾选开关时横排复选框（内联单值设置用，比逐行开关紧凑）。
    var compactBoolRow = false
    var layout: FieldLayout = .horizontal
    let onChange: ([String: JSONValue]) -> Void

    @State private var values: [String: JSONValue]
    @State private var arrayDrafts: [String: String]
    @FocusState private var focusedField: String?
    @State private var pickingApplication = false
    @State private var fieldForPathPicker: String?

    init(
        list: PluginManagementList,
        item: PluginManagementItem?,
        labelWidth: CGFloat = 130,
        compactBoolRow: Bool = false,
        layout: FieldLayout = .horizontal,
        onChange: @escaping ([String: JSONValue]) -> Void
    ) {
        self.list = list
        self.item = item
        self.labelWidth = labelWidth
        self.compactBoolRow = compactBoolRow
        self.layout = layout
        self.onChange = onChange
        let initial = Self.initialValues(list: list, item: item)
        _values = State(initialValue: initial)
        _arrayDrafts = State(initialValue: Self.initialArrayDrafts(list: list, values: initial))
    }

    /// 多行文本字段保留原始草稿（含行尾换行），避免输入过程中新行被即时裁掉。
    static func initialArrayDrafts(list: PluginManagementList, values: [String: JSONValue]) -> [String: String] {
        var drafts: [String: String] = [:]
        for field in list.fields where field.kind == .stringArray {
            if case .array(let items)? = values[field.key] {
                drafts[field.key] = items.map { HostManagementValueFormatter.text($0) }.joined(separator: "\n")
            }
        }
        return drafts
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

    /// 必填字段完成进度（仅统计当前可见且非只读的必填字段；供底栏状态提示）。
    static func requiredProgress(
        list: PluginManagementList,
        values: [String: JSONValue]
    ) -> (filled: Int, total: Int) {
        let required = visibleFields(list: list, values: values)
            .filter { $0.required && !$0.readonly }
        let filled = required.filter { field in
            switch field.kind {
            case .string, .keySpec, .applicationPath:
                if case .string(let s)? = values[field.key] {
                    return !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                return false
            case .stringArray:
                if case .array(let items)? = values[field.key] { return !items.isEmpty }
                return false
            case .hotkey, .inputChord:
                if case .object? = values[field.key] { return true }
                return false
            default:
                return true
            }
        }
        return (filled.count, required.count)
    }

    /// 堆叠布局字段区的估算高度（sheet 视口据此收紧，字段多时由外层封顶滚动）。
    static func estimatedStackedHeight(fields: [PluginManagementField]) -> CGFloat {
        let rows = fields.reduce(CGFloat(0)) { sum, field in
            if field.readonly { return sum + 38 }
            switch field.kind {
            case .string, .applicationPath:
                return sum + 68
            case .stringArray:
                return sum + 158
            case .bool:
                return sum + 24
            case .enumeration, .hotkey, .inputChord, .keySpec, .integer, .number:
                return sum + 48
            }
        }
        return rows + CGFloat(max(0, fields.count - 1)) * 18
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
        let fields = Self.visibleFields(list: list, values: values)
        let showsCheckboxRow = compactBoolRow && !fields.isEmpty
            && fields.allSatisfy { $0.kind == .bool && !$0.readonly }
        VStack(alignment: .leading, spacing: layout == .stacked ? 18 : 6) {
            if showsCheckboxRow {
                HStack(spacing: 18) {
                    ForEach(fields) { field in
                        Toggle(field.title, isOn: boolBinding(field.key))
                            .toggleStyle(.checkbox)
                    }
                }
            } else if layout == .stacked {
                ForEach(fields) { field in
                    stackedFieldRow(field)
                }
            } else {
                ForEach(fields) { field in
                    fieldRow(field)
                }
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
        // 水平紧凑布局：标签靠左、控件靠右（与声明式表单同口径），不再留固定
        // 标签列造成的空白；只读值以次级文字右对齐呈现。
        let isMultiline = field.kind == .stringArray && !field.readonly
        HStack(alignment: isMultiline ? .top : .center, spacing: 12) {
            HStack(spacing: 3) {
                Text(field.title)
                    .font(.system(size: 13, weight: .medium))
                if field.required && !field.readonly {
                    Text("*").foregroundStyle(.red)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if field.readonly {
                Text(HostManagementValueFormatter.text(values[field.key] ?? .null))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .textSelection(.enabled)
                    .frame(maxWidth: 360, alignment: .trailing)
            } else {
                editor(for: field)
                    .frame(maxWidth: 320, alignment: .trailing)
            }
        }
    }

    // MARK: 堆叠布局（sheet 编辑器：标签置顶 + 说明右对齐 + 下沉式输入槽）

    @ViewBuilder
    private func stackedFieldRow(_ field: PluginManagementField) -> some View {
        if field.kind == .bool && !field.readonly {
            HStack(alignment: .center, spacing: 8) {
                stackedLabel(field)
                Spacer(minLength: 8)
                Toggle("", isOn: boolBinding(field.key))
                    .toggleStyle(.switch)
                    .labelsHidden()
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    stackedLabel(field)
                    Spacer(minLength: 8)
                    if let hint = stackedHint(for: field) {
                        Text(hint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                if field.readonly {
                    Text(HostManagementValueFormatter.text(values[field.key] ?? .null))
                        .font(.system(size: 13))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    stackedEditor(for: field)
                }
            }
        }
    }

    private func stackedLabel(_ field: PluginManagementField) -> some View {
        HStack(spacing: 3) {
            Text(field.title)
                .font(.system(size: 13, weight: .medium))
            if field.required && !field.readonly {
                Text("*")
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
            }
        }
    }

    private func stackedHint(for field: PluginManagementField) -> String? {
        guard field.kind == .stringArray else { return nil }
        return field.placeholder ?? "每行一项"
    }

    /// 下沉式输入槽：外圈浅凹槽 + 内圈白底输入，形成「表单底 — 输入槽 — 输入框」三层。
    private func inputWell<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(4)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor).opacity(0.5))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 1)
            }
    }

    private func inputBorder(_ field: PluginManagementField) -> some View {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
            .strokeBorder(
                focusedField == field.key
                    ? Color.accentColor
                    : Color(nsColor: .separatorColor).opacity(0.9),
                lineWidth: focusedField == field.key ? 2 : 1
            )
    }

    private func arrayStats(_ draft: String) -> (count: Int, chars: Int) {
        let lines = draft
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return (lines.count, lines.reduce(0) { $0 + $1.count })
    }

    @ViewBuilder
    private func stackedEditor(for field: PluginManagementField) -> some View {
        switch field.kind {
        case .string:
            inputWell {
                if field.isSecret {
                    SecureField(field.placeholder ?? "留空保持不变", text: stringBinding(field.key))
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                        .focused($focusedField, equals: field.key)
                        .background(Color(nsColor: .textBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay { inputBorder(field) }
                } else {
                    TextField(field.placeholder ?? "", text: stringBinding(field.key))
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                        .focused($focusedField, equals: field.key)
                        .background(Color(nsColor: .textBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay { inputBorder(field) }
                }
            }
        case .applicationPath:
            HStack(spacing: 8) {
                inputWell {
                    TextField(field.placeholder ?? "", text: stringBinding(field.key))
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                        .focused($focusedField, equals: field.key)
                        .background(Color(nsColor: .textBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay { inputBorder(field) }
                }
                Button("选择应用…") {
                    fieldForPathPicker = field.key
                    pickingApplication = true
                }
            }
        case .stringArray:
            let draft = arrayDrafts[field.key] ?? ""
            let stats = arrayStats(draft)
            inputWell {
                ZStack(alignment: .topLeading) {
                    TextEditor(text: stringArrayBinding(field.key))
                        .font(.system(size: 13))
                        .scrollContentBackground(.hidden)
                        .scrollIndicators(.never)
                        .focused($focusedField, equals: field.key)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 6)
                        .padding(.bottom, stats.count > 0 ? 18 : 0)
                        .frame(height: 126)
                    if draft.isEmpty {
                        Text(field.placeholder ?? "每行一项")
                            .font(.system(size: 13))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 14)
                            .allowsHitTesting(false)
                    }
                }
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay { inputBorder(field) }
                .overlay(alignment: .bottomTrailing) {
                    if stats.count > 0 {
                        Text("\(stats.count) 项 · \(stats.chars) 字")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.bottom, 6)
                            .allowsHitTesting(false)
                    }
                }
            }
        default:
            editor(for: field)
        }
    }

    @ViewBuilder
    private func editor(for field: PluginManagementField) -> some View {
        switch field.kind {
        case .string:
            if field.isSecret {
                // 已存秘密不回传宿主：描述值为空串，留空即保持不变。
                SecureField(field.placeholder ?? "留空保持不变", text: stringBinding(field.key))
                    .textFieldStyle(.roundedBorder)
            } else {
                TextField(field.placeholder ?? "", text: stringBinding(field.key))
                    .textFieldStyle(.roundedBorder)
            }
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
            // 多行文本用 TextEditor：Return 稳定换行，不触发表单默认按钮（保存）。
            ZStack(alignment: .topLeading) {
                if (arrayDrafts[field.key] ?? "").isEmpty {
                    Text(field.placeholder ?? "每行一项")
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 6)
                        .allowsHitTesting(false)
                }
                TextEditor(text: stringArrayBinding(field.key))
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .scrollIndicators(.never)
                    .focused($focusedField, equals: field.key)
                    .frame(height: 72)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay {
                // 与单行 TextField（roundedBorder）同一圆角与描边口径，只保留聚焦强调。
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(
                        focusedField == field.key
                            ? Color.accentColor
                            : Color(nsColor: .separatorColor),
                        lineWidth: focusedField == field.key ? 2 : 1
                    )
            }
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
            get: { arrayDrafts[key] ?? "" },
            set: { text in
                arrayDrafts[key] = text
                let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                values[key] = .array(lines.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.map { .string($0) })
            }
        )
    }
}

/// 通用条目编辑 sheet：字段编辑区（ManagementItemFieldsView）+ 固定底部保存栏；
/// 必填未齐时禁用保存并给出原因，保存失败时在栏内呈现错误。
/// 保存回传字段值给宿主操作层：返回 nil 表示成功，否则为错误文案。
struct HostManagementItemEditorView: View {
    let list: PluginManagementList
    let item: PluginManagementItem?
    let onSave: @Sendable ([String: JSONValue]) async -> String?

    @Environment(\.dismiss) private var dismiss
    @State private var values: [String: JSONValue]
    @State private var saving = false
    @State private var saveError: String?
    @State private var confirmingSave = false

    init(list: PluginManagementList, item: PluginManagementItem?, onSave: @escaping @Sendable ([String: JSONValue]) async -> String?) {
        self.list = list
        self.item = item
        self.onSave = onSave
        _values = State(initialValue: ManagementItemFieldsView.initialValues(list: list, item: item))
    }

    private var isValid: Bool {
        ManagementItemFieldsView.isValid(list: list, values: values)
    }

    /// 新增时沿用按钮文案去掉省略号作弹窗标题（按钮表达动作，标题不需要省略号）。
    private var sheetTitle: String {
        guard item == nil else { return "编辑\(list.title)" }
        return list.createTitle.hasSuffix("…")
            ? String(list.createTitle.dropLast())
            : list.createTitle
    }

    private var sheetSubtitle: String {
        item == nil ? "填写必填字段后保存到「\(list.title)」" : "修改后保存，立即生效"
    }

    /// 字段区高度：按可见字段估算，短表单不拖空白；字段多时上限 420 内部滚动。
    private var fieldsHeight: CGFloat {
        let fields = ManagementItemFieldsView.visibleFields(list: list, values: values)
        return min(420, max(24, ManagementItemFieldsView.estimatedStackedHeight(fields: fields)))
    }

    private var requiredProgress: (filled: Int, total: Int) {
        ManagementItemFieldsView.requiredProgress(list: list, values: values)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 页头：图标瓦片 + 标题/副标题 + 圆形关闭按钮。
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor).opacity(0.55))
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1)
                    Image(systemName: item == nil ? "plus" : "pencil")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
                .frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(sheetTitle)
                        .font(.system(size: 15, weight: .semibold))
                    Text(sheetSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 1)
                Spacer(minLength: 8)
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("关闭")
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 14)

            ScrollView {
                ManagementItemFieldsView(list: list, item: item, layout: .stacked) { newValues in
                    values = newValues
                }
            }
            .frame(height: fieldsHeight)
            .padding(.horizontal, 20)
            .padding(.bottom, 20)

            Divider()

            // 底栏：左侧状态指示 + 右侧取消/保存。
            HStack(alignment: .center, spacing: 8) {
                if saving {
                    ProgressView().controlSize(.small)
                    Text("保存中…").font(.caption).foregroundStyle(.secondary)
                } else if let saveError {
                    Circle().fill(Color.red).frame(width: 7, height: 7)
                    Text(saveError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                } else if isValid {
                    Circle().fill(Color(nsColor: .systemGreen)).frame(width: 7, height: 7)
                    Text("各项已就绪").font(.caption).foregroundStyle(.secondary)
                } else {
                    Circle().fill(Color(nsColor: .tertiaryLabelColor)).frame(width: 7, height: 7)
                    Text("必填项未齐全").font(.caption).foregroundStyle(.secondary)
                    if requiredProgress.total > 0 {
                        Text("· \(requiredProgress.filled) / \(requiredProgress.total) 已填写")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer(minLength: 8)
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") {
                    if list.confirmMessage != nil { confirmingSave = true } else { save() }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(saving || !isValid)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .onChange(of: values) { _, _ in saveError = nil }
        .confirmationDialog(
            list.confirmMessage ?? "", isPresented: $confirmingSave
        ) {
            Button("保存") { save() }
            Button("取消", role: .cancel) {}
        }
        .frame(width: 520)
    }

    private func save() {
        saving = true
        saveError = nil
        Task {
            let error = await onSave(
                ManagementItemFieldsView.collectedValues(list: list, values: values)
            )
            saving = false
            if let error {
                saveError = error
            } else {
                dismiss()
            }
        }
    }
}

/// 内联单条编辑器（单条目可更新列表）：字段直接在卡内编辑，修改即自动保存
/// （去抖 600ms，不设还原/保存按钮；仅保存失败或必填未齐时在卡内提示）；
/// 保存经与 sheet 相同的 upsert 回写并以返回描述刷新。
struct InlineManagementListEditor: View {
    let list: PluginManagementList
    let item: PluginManagementItem
    let onSave: @Sendable ([String: JSONValue]) async -> String?

    @State private var values: [String: JSONValue]
    @State private var saving = false
    @State private var saveError: String?
    /// 每次字段变更递增，驱动去抖自动保存任务（新编辑取消前一次未发出的提交）。
    @State private var editTick = 0
    @State private var confirmingSave = false
    /// 含外发确认文案的列表：本次编辑会话确认过一次后，后续修改直接自动保存，
    /// 避免每敲一个字都弹确认框。
    @State private var confirmedOnce = false

    init(
        list: PluginManagementList,
        item: PluginManagementItem,
        onSave: @escaping @Sendable ([String: JSONValue]) async -> String?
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
        SettingsDesignSectionCard(title: list.title) {
            ManagementItemFieldsView(list: list, item: item, labelWidth: 120, compactBoolRow: true) { newValues in
                values = newValues
                saveError = nil
                editTick += 1
            }
            if let saveError {
                Label(saveError, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !isValid {
                Text("必填项未齐全")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: editTick) {
            guard editTick > 0, isValid, isDirty else { return }
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, isValid, isDirty else { return }
            // 上一次提交仍在途时等它结束再补发，避免丢最后一次修改。
            while saving, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            guard !Task.isCancelled else { return }
            if list.confirmMessage != nil, !confirmedOnce {
                confirmingSave = true
            } else {
                save()
            }
        }
        .confirmationDialog(
            list.confirmMessage ?? "", isPresented: $confirmingSave
        ) {
            Button("保存") {
                confirmedOnce = true
                save()
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func save() {
        saving = true
        saveError = nil
        Task {
            let error = await onSave(
                ManagementItemFieldsView.collectedValues(list: list, values: values)
            )
            saving = false
            if let error {
                saveError = error
            }
        }
    }
}
