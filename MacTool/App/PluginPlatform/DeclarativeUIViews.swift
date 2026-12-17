//
// DeclarativeUIViews.swift
// MacTool App · PluginPlatform（应用组装面，不引用任何业务 Controller）
//
// 声明式界面 SwiftUI 视图与窗口入口（T41）：
// - DeclarativeComponentView 按 PluginUI 组件模型渲染（表单字段
//   控件序列、列表、表格、文本、图像、按钮），仅呈现与转发：
//   按钮点击经注入命令回调转发，图像资源/数据字节经注入加载
//   缝隙取数（符号走系统符号，缺失显示占位），不读写任何存储；
// - DeclarativeSettingsFormView 绑定 DeclarativeSettingsFormModel
//   草稿：字段控件按推导种类选择，编辑仅回写草稿，保存经模型
//   提交管线（净化 → 校验 → 保存缝隙），失败仅呈现类别令牌；
// - DeclarativeUIWindow 为静态呈现入口（窗口承载、防释放、
//   重复调用仅激活既有窗口），供后续 AppDelegate 一行接线：
//     DeclarativeUIWindow.present(platform:platform, pluginID:id,
//         contribution:contribution)
//   声明式设置表单视图另由宿主统一设置页（HostSettingsPageView）
//   聚合复用，多个插件的设置贡献在同一窗口内分区呈现。
//
// 本文件属 App 接线层，允许导入 SwiftUI/AppKit 与平台模块。
//

import AppKit
import CoreTypes
import Foundation
import PluginSDK
import PluginUI
import SwiftUI

// MARK: - 图像资源加载缝隙

/// 图像字节加载缝隙（注入点）：资源引用与数据引用经此取字节，
/// 符号名不走此缝隙（直接使用系统符号）。
protocol DeclarativeUIResourceLoading: Sendable {
    /// 取指定来源的图像字节；缺失返回 nil（视图显示占位）。
    func imageData(for source: DeclarativeImageSource) -> Data?
}

/// 不可用资源加载器（默认）：一切来源缺失，视图显示占位。
struct DeclarativeUIUnavailableResourceLoader: DeclarativeUIResourceLoading {
    /// 恒缺失。
    func imageData(for source: DeclarativeImageSource) -> Data? { nil }
}

/// 字典资源加载器：以来源值字符串为键的内存映射（测试与后续
/// 包内资源接线共用；生产窗口默认不使用本实现）。
struct DeclarativeUIDictionaryResourceLoader: DeclarativeUIResourceLoading {
    /// 来源值 → 字节映射。
    let resources: [String: Data]

    /// 公开构造。
    init(resources: [String: Data] = [:]) {
        self.resources = resources
    }

    /// 资源/数据引用按值查表；符号名恒 nil。
    func imageData(for source: DeclarativeImageSource) -> Data? {
        switch source {
        case .resourceReference(let value), .dataReference(let value):
            return resources[value]
        case .symbolName:
            return nil
        }
    }
}

// MARK: - 组件视图

/// 声明式组件视图：按组件模型递归呈现，仅转发命令回调与资源加载。
struct DeclarativeComponentView: View {
    /// 根组件节点。
    let component: DeclarativeComponent
    /// 按钮点击回调（转发命令 ID，由宿主装配侧执行）。
    let onCommand: (CommandID) -> Void
    /// 图像字节加载缝隙。
    let resourceLoader: any DeclarativeUIResourceLoading

    /// 以注入回调与加载缝隙构造。
    init(
        component: DeclarativeComponent,
        onCommand: @escaping (CommandID) -> Void = { _ in },
        resourceLoader: any DeclarativeUIResourceLoading =
            DeclarativeUIUnavailableResourceLoader()
    ) {
        self.component = component
        self.onCommand = onCommand
        self.resourceLoader = resourceLoader
    }

    var body: some View {
        switch component {
        case .form(_, _, let children):
            VStack(alignment: .leading, spacing: 8) {
                ForEach(children) { child in
                    DeclarativeComponentView(
                        component: child, onCommand: onCommand,
                        resourceLoader: resourceLoader
                    )
                }
            }
        case .list(_, let children):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(children) { child in
                    DeclarativeComponentView(
                        component: child, onCommand: onCommand,
                        resourceLoader: resourceLoader
                    )
                }
            }
        case .table(_, let columns, let rows):
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 12) {
                    ForEach(columns) { column in
                        Text(column.title)
                            .bold()
                            .frame(minWidth: 80, alignment: .leading)
                    }
                }
                Divider()
                ForEach(rows) { row in
                    HStack(spacing: 12) {
                        ForEach(Array(row.cells.enumerated()), id: \.offset) { cell in
                            Text(cell.element)
                                .frame(minWidth: 80, alignment: .leading)
                        }
                    }
                }
            }
        case .text(_, let text):
            Text(text)
        case .image(_, let source, _):
            imageView(for: source)
        case .button(_, let title, let commandID):
            Button(title) { onCommand(commandID) }
        }
    }

    /// 图像呈现：符号直接使用系统符号；资源/数据字节经缝隙加载，
    /// 缺失或不可解码时显示占位。
    @ViewBuilder
    private func imageView(for source: DeclarativeImageSource) -> some View {
        switch source {
        case .symbolName(let name):
            Image(systemName: name)
        case .resourceReference, .dataReference:
            if let data = resourceLoader.imageData(for: source),
                let nsImage = NSImage(data: data) {
                Image(nsImage: nsImage)
            } else {
                Label("图片不可用", systemImage: "photo")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - 设置表单视图

/// 设置表单视图：绑定表单模型草稿；编辑回写草稿，保存在主线程
/// 任务中经模型提交管线执行，完成后刷新呈现（错误经模型类别
/// 令牌与字段映射呈现，不回显底层正文）。
struct DeclarativeSettingsFormView: View {
    /// 表单模型（页面状态与提交的唯一来源）。
    @State private var form: DeclarativeSettingsFormModel
    /// 异步完成后强制重读模型状态的刷新标记。
    @State private var refreshTick = 0
    /// 仅用户编辑字段时递增：驱动去抖自动保存（新编辑取消前一次未发出的提交；
    /// 保存失败后不自动重试，待下一次编辑再触发）。
    @State private var editTick = 0
    /// 还原后递增：使各字段编辑器以表单值重建本地状态（编辑器 @State 初值在构造时取）。
    @State private var resetToken = 0
    /// 内嵌模式（宿主统一设置页分区内）：不自带标题/滚动/最小尺寸与容器内边距，
    /// 由外层页面与共享分节卡片承载；独立窗口模式保持既有整窗形态。
    private let embedded: Bool
    /// 内嵌分节卡标题：非 nil 时表单自行承载分节卡。
    private let sectionTitle: String?

    /// 以注入表单模型构造。
    init(form: DeclarativeSettingsFormModel, embedded: Bool = false, sectionTitle: String? = nil) {
        _form = State(initialValue: form)
        self.embedded = embedded
        self.sectionTitle = sectionTitle
    }

    var body: some View {
        Group {
            if embedded {
                // 内嵌形态：修改即自动保存（600ms 去抖），不再呈现「已保存/还原/保存」；
                // 仅在保存失败时于卡内给出错误提示。
                // swiftlint:disable:next redundant_discardable_let
                let _ = refreshTick
                if let sectionTitle {
                    SettingsDesignSectionCard(title: sectionTitle) {
                        fieldsContent
                        embeddedSaveFailure
                    }
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        fieldsContent
                        embeddedSaveFailure
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text(form.title).font(.headline)
                    ScrollView {
                        fieldsContent
                    }
                    HStack(spacing: 8) {
                        statusText
                        Spacer()
                        Button("还原") { restore() }
                            .disabled(form.isSubmitting || !form.isDirty)
                        Button("保存") { submit() }
                            .disabled(form.isSubmitting || !form.isDirty)
                    }
                }
                .padding(12)
                .frame(minWidth: 480, minHeight: 360)
            }
        }
        .task {
            if await form.reload() {
                await MainActor.run { refreshTick += 1 }
            }
        }
        // 自动保存：编辑去抖 600ms 后提交（校验失败/上次保存失败时不重试，
        // 待下一次编辑再触发）。
        .task(id: editTick) {
            guard editTick > 0, form.isDirty, form.fieldErrors.isEmpty else { return }
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, form.isDirty, form.fieldErrors.isEmpty else { return }
            _ = await form.submit()
            refreshTick += 1
        }
    }

    /// 内嵌形态仅在保存失败时呈现类别化错误（稳态不占任何行）。
    @ViewBuilder private var embeddedSaveFailure: some View {
        if let category = form.lastErrorCategory {
            Label("保存失败（类别 \(category.rawValue)）", systemImage: "exclamationmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 字段区（内嵌/独立窗口共用）：按 x-group 连续段分组（段题为共享分节
    /// 标签样式）、x-visibleWhen 过滤不可见字段、x-density 决定行尾间距。
    /// 分组首个字段前不加段间距，其余段题上方留白大于段内行距。
    @ViewBuilder
    private var fieldsContent: some View {
        // swiftlint:disable:next redundant_discardable_let
        let _ = refreshTick
        let groups = form.visibleGroups()
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(groups.enumerated()), id: \.offset) { groupIndex, group in
                VStack(alignment: .leading, spacing: 0) {
                    if let groupTitle = group.title {
                        SettingsDesignSectionLabel(groupTitle)
                            .padding(.top, groupIndex == 0 ? 0 : 8)
                            .padding(.bottom, 2)
                    }
                    ForEach(Array(group.fields.enumerated()), id: \.element.id) { fieldIndex, field in
                        fieldRow(field)
                        if fieldIndex < group.fields.count - 1 {
                            Divider()
                                .opacity(0.5)
                                .padding(.vertical, form.isCompactRow(field) ? 4 : 6)
                        }
                    }
                }
                // 无标题段紧贴前一段时补段外间距（有标题段由段题上边距负责）。
                .padding(.top, groupIndex == 0 || group.title != nil ? 0 : 6)
                if groupIndex < groups.count - 1 {
                    Divider().opacity(0.5).padding(.vertical, 8)
                }
            }
        }
    }

    /// 页脚状态：保存中 / 失败类别（含）。未保存 / 已保存四态互斥呈现。
    @ViewBuilder private var statusText: some View {
        if form.isSubmitting {
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                Text("保存中…")
            }
            .font(.caption).foregroundStyle(.secondary)
        } else if let category = form.lastErrorCategory {
            Label("保存失败（类别 \(category.rawValue)）", systemImage: "exclamationmark.circle.fill")
                .font(.caption).foregroundStyle(.red)
        } else if form.isDirty {
            SettingsDesignStatusDot(tone: .warn, label: "有未保存更改")
        } else {
            SettingsDesignStatusDot(tone: .good, label: "已保存")
        }
    }

    /// 单字段行：左标题/说明（占满剩余宽度）+ 右对齐控件（系统设置页式排布）；
    /// 逐字段错误贴在控件下方呈现（改对即随错误映射清除），不再挤占标题行。
    @ViewBuilder
    private func fieldRow(_ field: DeclarativeSettingsField) -> some View {
        // 视图构建器需读取状态以订阅刷新（保留显式绑定形态）。
        // swiftlint:disable:next redundant_discardable_let
        let _ = refreshTick
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if let iconName = field.iconName,
                        NSImage(systemSymbolName: iconName, accessibilityDescription: nil) != nil {
                        Image(systemName: iconName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(field.displayTitle)
                        .font(.system(size: 13, weight: .medium))
                    if field.isRequired {
                        Text("*").foregroundStyle(.red)
                    }
                }
                if let description = field.description {
                    // 描述常显至多三行（单列详情下全文可读）；更长内容悬停提示兜底。
                    Text(description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(description)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 3) {
                DeclarativeSettingsFieldEditorView(
                    field: field,
                    form: form,
                    initialText: Self.text(for: field, in: form),
                    initialBool: Self.boolValue(for: field, in: form),
                    initialEnum: Self.enumValue(for: field, in: form),
                    refreshTick: $refreshTick,
                    editTick: $editTick
                )
                .id("\(field.name)-\(resetToken)")
                if let token = form.fieldErrors[field.name] {
                    Text(token.rawValue)
                        .foregroundStyle(.red)
                        .font(.caption)
                }
            }
            .accessibilityIdentifier("declarative-field-\(field.name)")
        }
    }

    /// 还原：经模型 reload 以已保存快照覆盖草稿，并使编辑器以基线值重建。
    private func restore() {
        Task { @MainActor in
            _ = await form.reload()
            resetToken += 1
            refreshTick += 1
        }
    }

    /// 保存：经模型提交管线写入（净化/校验/基线 revision 语义
    /// 全部在模型内），完成后刷新呈现。
    private func submit() {
        Task { @MainActor in
            _ = await form.submit()
            refreshTick += 1
        }
    }

    /// 字段初值文本（字符串原样；数值规范化文本；复合值 JSON 文本）。
    private static func text(
        for field: DeclarativeSettingsField,
        in form: DeclarativeSettingsFormModel
    ) -> String {
        guard let value = form.value(for: field.name) else {
            return valueText(field.defaultValue)
        }
        return valueText(value)
    }

    private static func valueText(_ value: JSONValue?) -> String {
        guard let value else { return "" }
        switch value {
        case .string(let string):
            return string
        case .number(let number):
            if let intValue = number.intValue {
                return String(intValue)
            }
            return String(number.doubleValue)
        case .bool(let bool):
            return bool ? "true" : "false"
        case .array, .object:
            return jsonText(value)
        case .null:
            return ""
        }
    }

    private static func jsonText(_ value: JSONValue) -> String {
        // 编码器产出必为 UTF-8 JSON；解码失败返回空串兜底（不臆测字节）。
        if let text = String(bytes: StrictJSON.encode(value), encoding: .utf8) {
            return text
        }
        return ""
    }

    /// 字段初值布尔（缺失归 false）。
    private static func boolValue(
        for field: DeclarativeSettingsField,
        in form: DeclarativeSettingsFormModel
    ) -> Bool {
        if case .bool(let bool) = form.value(for: field.name) {
            return bool
        }
        if case .bool(let bool) = field.defaultValue {
            return bool
        }
        return false
    }

    /// 字段初值枚举（缺失归首个可选值，再缺失归 null）。
    private static func enumValue(
        for field: DeclarativeSettingsField,
        in form: DeclarativeSettingsFormModel
    ) -> JSONValue {
        if let value = form.value(for: field.name) {
            return value
        }
        if let fallback = field.enumValues?.first {
            return fallback
        }
        return .null
    }
}

/// 单字段编辑器：本地状态呈现、变更回写表单草稿（不直接读写存储）。
private struct DeclarativeSettingsFieldEditorView: View {
    /// 字段模型。
    let field: DeclarativeSettingsField
    /// 表单模型（草稿回写目标）。
    let form: DeclarativeSettingsFormModel
    /// 刷新标记绑定（回写后通知父视图重读错误映射）。
    @Binding var refreshTick: Int
    /// 编辑标记绑定（仅用户改动草稿时递增，驱动父视图去抖自动保存）。
    @Binding var editTick: Int

    /// 文本类控件本地文本。
    @State private var textValue: String
    /// 布尔控件本地值。
    @State private var boolValue: Bool
    /// 枚举控件本地值。
    @State private var enumValue: JSONValue

    /// 以父视图计算的初值构造（本地状态只经回写同步草稿）。
    init(
        field: DeclarativeSettingsField,
        form: DeclarativeSettingsFormModel,
        initialText: String,
        initialBool: Bool,
        initialEnum: JSONValue,
        refreshTick: Binding<Int>,
        editTick: Binding<Int>
    ) {
        self.field = field
        self.form = form
        self._refreshTick = refreshTick
        self._editTick = editTick
        _textValue = State(initialValue: initialText)
        _boolValue = State(initialValue: initialBool)
        _enumValue = State(initialValue: initialEnum)
    }

    var body: some View {
        editor
            .onChange(of: textValue) { _, _ in commitText() }
            .onChange(of: boolValue) { _, _ in commitBool() }
            .onChange(of: enumValue) { _, _ in commitEnum() }
    }

    /// 控件选择：x-widget 提示优先（不兼容时字段构造已降级 default），
    /// 其余按种类默认控件。
    @ViewBuilder
    private var editor: some View {
        if field.widget == .segmented, field.kind == .enumeration {
            Picker("", selection: $enumValue) {
                ForEach(
                    Array((field.enumValues ?? []).enumerated()),
                    id: \.offset
                ) { entry in
                    Text(enumTitle(for: entry.element))
                        .tag(entry.element)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            // 按选项数取宽（上限 360）：单列详情下可随选项数展开，避免长标题截断。
            .frame(width: min(360, max(116, CGFloat((field.enumValues ?? []).count) * 76)))
        } else if field.widget == .slider && (field.kind == .integer || field.kind == .number) {
            sliderEditor
        } else if field.widget == .textarea, field.kind == .string {
            TextField("", text: $textValue, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(3...6)
                .frame(maxWidth: 420, alignment: .leading)
        } else {
            kindEditor
        }
    }

    /// 滑杆控件（x-widget=slider）：数值文本框 + 滑杆，步长与数值步进同口径。
    @ViewBuilder
    private var sliderEditor: some View {
        if let minimum = field.minimum, let maximum = field.maximum, minimum < maximum {
            HStack(spacing: 6) {
                TextField("", text: $textValue)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 64)
                Slider(
                    value: Binding(
                        get: { min(max(Double(textValue) ?? minimum, minimum), maximum) },
                        set: { textValue = formatNumber(min(max($0, minimum), maximum)) }
                    ),
                    in: minimum...maximum,
                    step: field.kind == .integer ? 1 : numericStep
                )
                .frame(maxWidth: 300)
            }
            .accessibilityElement(children: .contain)
        } else {
            kindEditor
        }
    }

    @ViewBuilder
    private var kindEditor: some View {
        switch field.kind {
        case .boolean:
            Toggle("", isOn: $boolValue)
                .toggleStyle(.switch)
                .labelsHidden()
        case .enumeration:
            Picker("", selection: $enumValue) {
                ForEach(
                    Array((field.enumValues ?? []).enumerated()),
                    id: \.offset
                ) { entry in
                    Text(enumTitle(for: entry.element))
                        .tag(entry.element)
                }
            }
            .labelsHidden()
            .frame(minWidth: 160, maxWidth: 280, alignment: .leading)
        case .integer, .number:
            if let minimum = field.minimum, let maximum = field.maximum {
                HStack(spacing: 6) {
                    TextField("", text: $textValue)
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 76)
                    Stepper("", onIncrement: { bump(by: 1) }, onDecrement: { bump(by: -1) })
                        .labelsHidden()
                }
                .accessibilityElement(children: .contain)
            } else {
                TextField("", text: $textValue)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 130)
            }
        case .string:
            TextField("", text: $textValue)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 360, alignment: .leading)
        case .array, .object, .unconstrained:
            TextField("", text: $textValue)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 420, alignment: .leading)
        }
    }

    /// 枚举选项标题：x-enumTitles 映射优先（字符串值原样、整数值以十进制串为键），缺失回退标量文本。
    private func enumTitle(for value: JSONValue) -> String {
        let key: String?
        switch value {
        case .string(let raw):
            key = raw
        case .number(let number):
            key = number.intValue.map { String(Int($0)) } ?? String(number.doubleValue)
        default:
            key = nil
        }
        if let key, let title = field.enumTitles?[key] {
            return title
        }
        return Self.label(for: value)
    }

    /// 步进器步长：整数 1；数值按量程取 0.1/0.05。
    private var numericStep: Double {
        guard field.kind == .number,
              let minimum = field.minimum, let maximum = field.maximum
        else { return 1 }
        return (maximum - minimum) > 2 ? 0.1 : 0.05
    }

    /// 步进当前文本数值（解析失败以缺省/下限为基），钳制到 schema 量程后回写文本（经 onChange 提交草稿）。
    private func bump(by direction: Int) {
        guard let minimum = field.minimum, let maximum = field.maximum else { return }
        let fallback: Double
        if case .number(let number) = field.defaultValue {
            fallback = number.doubleValue
        } else {
            fallback = minimum
        }
        let current = Double(textValue) ?? fallback
        let raw = current + numericStep * Double(direction)
        let stepped = field.kind == .integer ? raw.rounded() : (raw * 100).rounded() / 100
        let clamped = min(maximum, max(minimum, stepped))
        textValue = formatNumber(clamped)
    }

    /// 数值文本规范化：整数值去小数点；其余保留两位（量程步进均为两位内）。
    private func formatNumber(_ value: Double) -> String {
        if field.kind == .integer || value == value.rounded() {
            return String(Int(value.rounded()))
        }
        return String((value * 100).rounded() / 100)
    }

    /// 文本回写：按字段种类解析（解析失败保留文本原样，校验阶段
    /// 以类型错误呈现）。
    private func commitText() {
        let value: JSONValue
        switch field.kind {
        case .integer:
            if let intValue = Int64(textValue),
                let number = try? JSONNumber(intValue) {
                value = .number(number)
            } else {
                value = .string(textValue)
            }
        case .number:
            if let doubleValue = Double(textValue),
                let number = try? JSONNumber(doubleValue) {
                value = .number(number)
            } else {
                value = .string(textValue)
            }
        case .array, .object, .unconstrained:
            if let data = textValue.data(using: .utf8),
                let parsed = try? StrictJSON.parse(data) {
                value = parsed
            } else {
                value = .string(textValue)
            }
        default:
            value = .string(textValue)
        }
        form.setValue(value, for: field.name)
        refreshTick += 1
        editTick += 1
    }

    /// 布尔回写。
    private func commitBool() {
        form.setValue(.bool(boolValue), for: field.name)
        refreshTick += 1
        editTick += 1
    }

    /// 枚举回写。
    private func commitEnum() {
        form.setValue(enumValue, for: field.name)
        refreshTick += 1
        editTick += 1
    }

    /// 枚举值展示文本（标量规范化文本；复合值 JSON 文本）。
    private static func label(for value: JSONValue) -> String {
        switch value {
        case .string(let string):
            return string
        case .bool(let bool):
            return bool ? "true" : "false"
        case .number(let number):
            if let intValue = number.intValue {
                return String(intValue)
            }
            return String(number.doubleValue)
        case .null:
            return "null"
        case .array, .object:
            // 编码器产出必为 UTF-8 JSON；解码失败返回空串兜底（不臆测字节）。
            if let text = String(bytes: StrictJSON.encode(value), encoding: .utf8) {
                return text
            }
            return ""
        }
    }
}

// MARK: - 窗口呈现入口

/// 声明式界面窗口静态呈现入口（供 AppDelegate 后续一行接线）。
@MainActor
enum DeclarativeUIWindow {
    /// 设置表单窗口与组件窗口各自常驻复用（互不串页：此前两者共用一个
    /// 驻留引用，先开其一再调另一入口只会激活错位窗口）；关闭不释放、
    /// 重开不换内容视图（关窗释放曾致段错误，见插件管理窗口注释），
    /// 重复调用仅激活既有窗口。
    private static var retainedSettingsWindow: NSWindow?
    private static var retainedComponentWindow: NSWindow?
    /// 呈现进行中标记（防重复创建竞态）。
    private static var isPresenting = false

    /// 呈现设置表单窗口：经生产工厂装配真实设置存储保存缝隙，
    /// 加载快照后呈现；已有窗口仅激活前置。保存缝隙装配失败时不呈现
    /// 窗口（不伪造可配置状态）。
    static func present(
        platform: ProductionPluginPlatform,
        pluginID: PluginID,
        contribution: SettingsContribution
    ) {
        if let window = retainedSettingsWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        guard !isPresenting else { return }
        isPresenting = true
        Task { @MainActor in
            defer { isPresenting = false }
            guard retainedSettingsWindow == nil,
                let saver = try? await platform.makeDeclarativeSettingsSaver(
                    pluginID: pluginID, contribution: contribution
                ) else {
                return
            }
            let form = DeclarativeSettingsFormModel(
                contribution: contribution, saver: saver
            )
            let hostingView = NSHostingView(rootView: DeclarativeSettingsFormView(form: form))
            retainedSettingsWindow = presentHostingView(hostingView, title: contribution.title)
        }
    }

    /// 呈现声明式组件树窗口（工具界面）：按钮经命令回调转发，
    /// 图像字节经加载缝隙；已有窗口仅激活前置。
    static func present(
        component: DeclarativeComponent,
        title: String,
        onCommand: @escaping (CommandID) -> Void = { _ in },
        resourceLoader: any DeclarativeUIResourceLoading =
            DeclarativeUIUnavailableResourceLoader()
    ) {
        if let window = retainedComponentWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let hostingView = NSHostingView(rootView: DeclarativeComponentView(
            component: component, onCommand: onCommand,
            resourceLoader: resourceLoader
        ))
        retainedComponentWindow = presentHostingView(hostingView, title: title)
    }

    /// 创建呈现窗口（调用方负责持有引用；窗口常驻复用，关闭不释放）。
    private static func presentHostingView(_ hostingView: NSView, title: String) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 460),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.contentView = hostingView
        window.center()
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return window
    }
}
