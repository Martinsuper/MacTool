import SwiftUI

/// 区分功能开关、系统权限和监听运行状态，避免把权限状态当作实际可用状态。
struct InputMonitorStatus: Equatable {
    let tapActive: Bool
    var enabled = true
    var accessibility = true
    var creationFailed = false

    var isReady: Bool { enabled && accessibility && tapActive }

    var title: String {
        if !enabled { return "鼠标增强已关闭" }
        if !accessibility { return "输入监听等待辅助功能授权" }
        if tapActive { return "输入监听已启用" }
        return creationFailed ? "输入监听启用失败" : "输入监听未启用"
    }

    var footer: String? {
        if !enabled { return "请先在概览中启用“鼠标与滚动”。" }
        if !accessibility { return "请先授予辅助功能权限，再重新启用输入监听。" }
        if tapActive { return nil }
        return "滚动增强与按键绑定当前不可用。请重新启用输入监听；若仍失败，请检查系统权限或重新打开 MacTool。"
    }

    var symbol: String {
        if !enabled { return "pause.circle" }
        return isReady ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
    }
}

struct ScrollingSettingsView: View {
    let controller: ScrollController

    var body: some View {
        @Bindable var settings = controller.settings
        let status = InputMonitorStatus(tapActive: controller.tapActive, enabled: controller.isEnabled,
                                        accessibility: AppPermissions.shared.accessibility,
                                        creationFailed: AppPermissions.shared.inputListenerFailed)
        if !status.isReady {
            MTSettingsSection(footer: status.footer) {
                Label(status.title, systemImage: status.symbol)
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("scroll-input-status")
                if controller.isEnabled {
                    Button("重新启用输入监听") {
                        AppPermissions.shared.refresh()
                        controller.reconnect()
                    }
                }
            }
        }
        WheelOptionsView(tuning: $settings.configuration.wheel)
    }
}

private struct WheelOptionsView: View {
    @Binding var tuning: WheelTuning

    var body: some View {
        MTSettingsSection(footer: "适用于普通鼠标，触控板沿用系统设置。") {
            HStack {
                Text("平滑滚动")
                Spacer()
                Toggle("平滑滚动", isOn: $tuning.smooth)
                    .labelsHidden()
                    .accessibilityIdentifier("scroll-smoothing-toggle")
            }
            .padding(.vertical, 5)
            if tuning.smooth {
                Divider()
                HStack(spacing: 16) {
                    Text("滚动速度")
                    Spacer(minLength: 0)
                    HStack(spacing: 8) {
                        Text("慢").foregroundStyle(.secondary)
                        Slider(value: $tuning.gain, in: 1...10) {
                            Text("滚动速度")
                        }
                        .labelsHidden()
                        .accessibilityIdentifier("scroll-speed-slider")
                        Text("快").foregroundStyle(.secondary)
                    }
                    .frame(width: 260)
                }
                .padding(.vertical, 5)
            }
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("反转滚轮方向")
                    Text("仅影响鼠标的上下滚动")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("反转滚轮方向", isOn: $tuning.reverse)
                    .labelsHidden()
                    .accessibilityHint("仅影响鼠标的上下滚动")
                    .accessibilityIdentifier("scroll-reverse-toggle")
            }
            .padding(.vertical, 5)
        }
        .toggleStyle(.switch)
        .controlSize(.small)
    }
}

struct ButtonsSettingsView: View {
    let controller: ScrollController

    var body: some View {
        @Bindable var settings = controller.settings
        RulesSection(controller: controller, rules: $settings.configuration.rules)
    }
}

private struct RulesSection: View {
    let controller: ScrollController
    @Binding var rules: [InputRule]
    @State private var expanded = Set<UUID>()

    var body: some View {
        MTSettingsSection("按键绑定", footer: "选择触发键和动作。权限恢复后，新设置立即生效。") {
            ForEach($rules) { $rule in
                let id = rule.id
                DisclosureGroup(isExpanded: Binding(
                    get: { expanded.contains(id) },
                    set: { if $0 { expanded.insert(id) } else { expanded.remove(id) } }
                )) {
                    editing($rule, id: id)
                } label: {
                    Text(rule.trigger.map { "\($0.label) · \(rule.action.label)" } ?? "新绑定")
                }
            }
            Button("添加按键绑定") {
                let draft = InputRule()
                rules.append(draft)
                expanded.insert(draft.id)
            }
            .accessibilityIdentifier("scroll-add-button-binding")
        }
    }

    private func editing(_ rule: Binding<InputRule>, id: UUID) -> some View {
        VStack(alignment: .leading) {
            HStack {
                Text("触发键")
                InputRecorder(label: rule.wrappedValue.trigger?.label ?? "录制触发键", controller: controller) { chord in
                    if let index = rules.firstIndex(where: { $0.id == id }) { rules[index].trigger = chord }
                }
                .accessibilityIdentifier("scroll-record-button-trigger")
            }
            Picker("动作", selection: rule.action) {
                ForEach(InputAction.allCases) { Text($0.label).tag($0) }
            }
            .accessibilityIdentifier("scroll-binding-action")
            if rule.wrappedValue.action == .shortcut {
                InputRecorder(label: rule.wrappedValue.output?.label ?? "录制要发送的快捷键", controller: controller) { chord in
                    if let index = rules.firstIndex(where: { $0.id == id }) { rules[index].output = chord }
                }
            }
            if rule.wrappedValue.action == .open || rule.wrappedValue.action == .script {
                TextField("文件的绝对路径", text: rule.path)
            }
            if rule.wrappedValue.action == .script {
                TextField("参数（每行一项）", text: Binding(
                    get: { rule.wrappedValue.arguments.joined(separator: "\n") },
                    set: { rule.wrappedValue.arguments = $0.split(separator: "\n").map(String.init) }
                ), axis: .vertical)
            }
            HStack {
                Toggle("启用", isOn: rule.enabled)
                Spacer()
                Button("移除", role: .destructive) { rules.removeAll { $0.id == id } }
            }
        }
    }
}

private struct InputRecorder: View {
    let label: String
    let controller: ScrollController
    let onChange: (InputChord) -> Void
    @State private var recording = false

    var body: some View {
        Button(recording ? "按下按键（Esc 取消）" : label) {
            if recording {
                controller.cancelRecording()
            } else {
                controller.recordInput { value in
                    recording = false
                    if let value { onChange(value) }
                }
                recording = true
            }
        }
        .onDisappear {
            if recording { controller.cancelRecording() }
        }
    }
}
