//
// InteractiveFormView.swift
// MacTool 插件平台 · PluginUI 模块 · InteractiveUI
//
// 交互表单视图（`InteractiveUIView.form`，第 5.1 节）：
// - 字段控件覆盖 text/password/textArea/toggle/dropdown/filePicker 六类，
//   初始值取字段声明值，编辑回写本地状态字典；
// - 纸面逻辑抽在 `InteractiveFormLogic`（归一化 + 必填/选项校验），
//   纯函数可单测：提交前先归一化再校验，校验通过才发出 formSubmitted，
//   带 values 的动作（submit 类触发提交，其余附当前值）经 actionTriggered
//   发出；
// - filePicker 经 AppKit NSOpenPanel 选择文件并回写路径字符串。
//

import AppKit
import Foundation
import PluginSDK
import SwiftUI

// MARK: - 纯逻辑：归一化与校验

/// 表单归一化与校验（纯函数）：把编辑字典按字段种类规范为可提交值，
/// 并产出逐字段错误（空串键除外时为空字典表示通过）。
public enum InteractiveFormLogic {
    /// 错误文案令牌：必填未填。
    public static let requiredError = "必填字段"
    /// 错误文案令牌：下拉值不在选项集内。
    public static let invalidOptionError = "选项无效"

    /// 按字段种类归一化全部字段值（缺失字段取种类缺省）。
    public static func normalizedValues(
        fields: [InteractiveFormField],
        values: [String: JSONValue]
    ) -> [String: JSONValue] {
        var normalized: [String: JSONValue] = [:]
        for field in fields {
            normalized[field.id] = normalizedValue(for: field, raw: values[field.id])
        }
        return normalized
    }

    /// 单字段归一化（种类缺省：文本空串、开关 false、下拉首选项或空串）。
    public static func normalizedValue(
        for field: InteractiveFormField,
        raw: JSONValue?
    ) -> JSONValue {
        switch field.kind {
        case .text, .password, .textArea, .filePicker:
            return .string(stringValue(raw))
        case .toggle:
            return .bool(boolValue(raw))
        case .dropdown:
            let candidate = stringValue(raw)
            if field.options.contains(where: { $0.value == candidate }) {
                return .string(candidate)
            }
            return .string(field.options.first?.value ?? "")
        }
    }

    /// 逐字段校验（基于原始值判定选项有效性，基于归一化判定必填）。
    public static func validationErrors(
        fields: [InteractiveFormField],
        values: [String: JSONValue]
    ) -> [String: String] {
        let normalized = normalizedValues(fields: fields, values: values)
        var errors: [String: String] = [:]
        for field in fields {
            if field.kind == .dropdown, !field.options.isEmpty,
                let raw = values[field.id], case .string(let rawString) = raw,
                !rawString.isEmpty,
                !field.options.contains(where: { $0.value == rawString }) {
                errors[field.id] = invalidOptionError
                continue
            }
            guard field.required else { continue }
            if case .string(let text) = normalized[field.id], text.isEmpty {
                errors[field.id] = requiredError
            }
        }
        return errors
    }

    /// 值转字符串（文本类归一化口径）：字符串原样、数字十进制、
    /// 布尔为 "true"/"false"，其余（含缺失）为空串。
    public static func stringValue(_ raw: JSONValue?) -> String {
        switch raw {
        case .string(let value):
            return value
        case .number(let number):
            switch number {
            case .int(let value): return String(value)
            case .double(let value): return String(value)
            }
        case .bool(let value):
            return value ? "true" : "false"
        default:
            return ""
        }
    }

    /// 值转布尔（toggle 归一化口径）：布尔原样，字符串 "true"/"1"/"on"
    /// （大小写不敏感）为真，其余为假。
    public static func boolValue(_ raw: JSONValue?) -> Bool {
        switch raw {
        case .bool(let value):
            return value
        case .string(let value):
            return ["true", "1", "on"].contains(value.lowercased())
        default:
            return false
        }
    }
}

// MARK: - 表单视图

/// 表单字段控件：text/password 单行输入，textArea 多行，
/// toggle 开关，dropdown 下拉，filePicker 文件选择按钮。
public struct HostInteractiveFormView: View {
    private let view: InteractiveFormView
    private let onEvent: (InteractiveUIEvent) -> Void

    @State private var values: [String: JSONValue]
    @State private var errors: [String: String] = [:]

    public init(
        view: InteractiveFormView,
        onEvent: @escaping (InteractiveUIEvent) -> Void
    ) {
        self.view = view
        self.onEvent = onEvent
        var initial: [String: JSONValue] = [:]
        for field in view.fields {
            initial[field.id] = InteractiveFormLogic.normalizedValue(
                for: field, raw: field.value
            )
        }
        _values = State(initialValue: initial)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let navigationTitle = view.navigationTitle {
                Text(navigationTitle)
                    .font(.headline)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(view.fields) { field in
                        fieldRow(field)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            InteractiveActionPanelView(actions: view.actions) { action in
                handleAction(action)
            }
            HStack {
                Spacer()
                Button(view.submitTitle ?? "提交") {
                    attemptSubmit()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(12)
    }

    // MARK: 字段行

    private func fieldRow(_ field: InteractiveFormField) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(field.title)
                .font(.subheadline)
            control(for: field)
            if let error = errors[field.id] {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(Color.red)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func control(for field: InteractiveFormField) -> some View {
        switch field.kind {
        case .text:
            TextField(field.placeholder ?? "", text: textBinding(for: field))
        case .password:
            SecureField(field.placeholder ?? "", text: textBinding(for: field))
        case .textArea:
            TextEditor(text: textBinding(for: field))
                .frame(minHeight: 60)
                .border(Color(nsColor: .separatorColor))
        case .toggle:
            Toggle(field.title, isOn: toggleBinding(for: field))
                .labelsHidden()
        case .dropdown:
            Picker(field.title, selection: textBinding(for: field)) {
                ForEach(field.options, id: \.value) { option in
                    Text(option.label).tag(option.value)
                }
            }
            .labelsHidden()
        case .filePicker:
            filePickerRow(field)
        }
    }

    private func filePickerRow(_ field: InteractiveFormField) -> some View {
        HStack(spacing: 8) {
            Text(currentText(for: field))
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(Color.secondary)
            Spacer()
            Button(field.placeholder ?? "选择文件…") {
                pickFile(for: field)
            }
        }
    }

    private func pickFile(for field: InteractiveFormField) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        values[field.id] = .string(url.path)
        errors.removeValue(forKey: field.id)
    }

    // MARK: 绑定与取值

    private func currentText(for field: InteractiveFormField) -> String {
        InteractiveFormLogic.stringValue(values[field.id])
    }

    private func textBinding(for field: InteractiveFormField) -> Binding<String> {
        Binding(
            get: { InteractiveFormLogic.stringValue(values[field.id]) },
            set: { newValue in
                values[field.id] = .string(newValue)
                errors.removeValue(forKey: field.id)
            }
        )
    }

    private func toggleBinding(for field: InteractiveFormField) -> Binding<Bool> {
        Binding(
            get: { InteractiveFormLogic.boolValue(values[field.id]) },
            set: { newValue in
                values[field.id] = .bool(newValue)
                errors.removeValue(forKey: field.id)
            }
        )
    }

    // MARK: 提交与动作

    /// 当前归一化值（提交前统一口径）。
    private func normalizedValues() -> [String: JSONValue] {
        InteractiveFormLogic.normalizedValues(fields: view.fields, values: values)
    }

    /// 提交：校验失败时回填错误且不发事件；通过时发 formSubmitted。
    private func attemptSubmit() {
        let validation = InteractiveFormLogic.validationErrors(
            fields: view.fields, values: values
        )
        errors = validation
        guard validation.isEmpty else { return }
        onEvent(.formSubmitted(values: normalizedValues()))
    }

    /// 动作条裁决：submit 类触发表单提交，其余附当前归一化值发出。
    private func handleAction(_ action: InteractiveAction) {
        if action.kind == .submit {
            attemptSubmit()
        } else {
            onEvent(.actionTriggered(
                actionID: action.id, itemID: nil, values: normalizedValues()
            ))
        }
    }
}
