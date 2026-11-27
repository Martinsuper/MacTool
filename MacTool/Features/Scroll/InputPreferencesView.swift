import SwiftUI
import UniformTypeIdentifiers

/// 输入监听状态对应的设置页文案。单独抽出，保证显示的状态与 `ScrollController.tapActive` 一一对应。
struct InputMonitorStatus: Equatable {
    let tapActive: Bool

    var title: String {
        tapActive ? "输入监听已启用" : "输入监听已被系统禁用"
    }

    var footer: String? {
        tapActive
            ? nil
            : "系统会在长时间运行后停用输入监听，或应用尚未获得「输入监控」权限。滚动增强与按键绑定此时不生效；点击“重新连接输入设备”即可恢复，无需重启。"
    }

    var symbol: String {
        tapActive ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
    }
}

struct ScrollingSettingsView: View {
    let controller: ScrollController
    @State private var addingApplication = false

    var body: some View {
        @Bindable var settings = controller.settings
        let status = InputMonitorStatus(tapActive: controller.tapActive)
        MTSettingsSection("输入监听", footer: status.footer) {
            HStack(spacing: 6) {
                Image(systemName: status.symbol)
                    .imageScale(.small)
                    .foregroundStyle(status.tapActive ? Color.secondary : Color.orange)
                Text(status.title)
                    .font(.system(size: 12))
                    .foregroundStyle(status.tapActive ? Color.secondary : Color.primary)
                Spacer(minLength: 0)
            }
            .accessibilityIdentifier("scroll-input-status")
            if !controller.tapActive {
                Button("重新连接输入设备") {
                    AppPermissions.shared.refresh()
                    controller.reconnect()
                }
            }
        }
        WheelOptionsView(tuning: $settings.configuration.wheel, controller: controller)
        MTSettingsSection("按应用设置", footer: "白名单开启时，鼠标增强仅对列表中的应用生效。") {
            Toggle("仅对列表中的应用生效", isOn: $settings.configuration.allowlist)
            ForEach($settings.configuration.profiles) { $profile in
                let id = profile.id
                DisclosureGroup(profile.name) {
                    Toggle("使用全局滚动设置", isOn: $profile.inherits)
                    if !profile.inherits { WheelOptionsView(tuning: $profile.wheel, controller: controller) }
                    Button("移除应用", role: .destructive) {
                        settings.configuration.profiles.removeAll { $0.id == id }
                    }
                }
            }
            Button("添加应用…") { addingApplication = true }
        }
        .fileImporter(isPresented: $addingApplication, allowedContentTypes: [.applicationBundle]) { result in
            if case let .success(url) = result { controller.settings.addProfile(url) }
        }
    }
}

private struct WheelOptionsView: View {
    @Binding var tuning: WheelTuning
    let controller: ScrollController

    var body: some View {
        MTSettingsSection("滚动", footer: "滚轮方向设置适用于普通鼠标。连续滚动设备默认沿用系统手势。") {
            Toggle("平滑滚动", isOn: $tuning.smooth)
            if tuning.smooth {
                Toggle("垂直平滑", isOn: $tuning.smoothVertical)
                Toggle("水平平滑", isOn: $tuning.smoothHorizontal)
                Toggle("处理连续滚动设备", isOn: $tuning.smoothContinuous)
                parameter("最短步长", $tuning.minimumStep, in: 0...100, step: 1)
                parameter("速度增益", $tuning.gain, in: 1...10, step: 0.1)
                parameter("平滑时间（秒）", $tuning.duration, in: 0.05...0.8, step: 0.01)
            }
            Toggle("反转滚动方向", isOn: $tuning.reverse)
            if tuning.reverse {
                Toggle("反转垂直滚动", isOn: $tuning.reverseVertical)
                Toggle("反转水平滚动", isOn: $tuning.reverseHorizontal)
            }
        }
        MTSettingsSection("按住时切换滚动方式") {
            option("加速键", selection: $tuning.accelerate)
            option("横向滚动", selection: $tuning.horizontal)
            option("暂停平滑", selection: $tuning.bypass)
        }
    }

    private func parameter(_ title: String, _ value: Binding<Double>, in range: ClosedRange<Double>, step: Double) -> some View {
        MTSettingsRow(title) {
            Slider(value: value, in: range, step: step) { Text(title) }.labelsHidden().frame(width: 150)
            Text(value.wrappedValue.formatted(.number.precision(.fractionLength(0...2))))
                .monospacedDigit().frame(width: 46, alignment: .trailing)
        }
    }

    private func option(_ title: String, selection: Binding<InputKey?>) -> some View {
        MTSettingsRow(title) {
            InputRecorder(label: selection.wrappedValue?.label ?? "录制", controller: controller) {
                selection.wrappedValue = $0.key
            }
            if selection.wrappedValue != nil {
                Button { selection.wrappedValue = nil } label: { Image(systemName: "xmark.circle") }
                    .help("清除按键")
            }
        }
    }
}

struct ButtonsSettingsView: View {
    let controller: ScrollController
    @State private var selectedProfile = ""

    var body: some View {
        @Bindable var settings = controller.settings
        MTSettingsSection("适用范围") {
            Picker("应用", selection: $selectedProfile) {
                Text("全局").tag("")
                ForEach(settings.configuration.profiles) { profile in
                    Text(profile.name).tag(profile.id)
                }
            }
            if settings.configuration.unsupportedRules > 0 {
                Text("有 \(settings.configuration.unsupportedRules) 项旧绑定需要在这里重新设置。旧配置仍保留在偏好设置中。")
                    .foregroundStyle(.secondary)
            }
        }
        if let profile = settings.configuration.profiles.first(where: { $0.id == selectedProfile }) {
            let custom = Binding(
                get: { settings.configuration.profiles.first(where: { $0.id == profile.id })?.rules != nil },
                set: { value in
                    if let index = settings.configuration.profiles.firstIndex(where: { $0.id == profile.id }) {
                        settings.configuration.profiles[index].rules = value ? settings.configuration.rules : nil
                    }
                }
            )
            MTSettingsSection(profile.name) { Toggle("独立按键绑定", isOn: custom) }
            if custom.wrappedValue {
                RulesSection(controller: controller, rules: Binding(
                    get: { settings.configuration.profiles.first(where: { $0.id == profile.id })?.rules ?? [] },
                    set: { rules in
                        if let index = settings.configuration.profiles.firstIndex(where: { $0.id == profile.id }) {
                            settings.configuration.profiles[index].rules = rules
                        }
                    }
                ))
                .id(profile.id)
            }
        } else {
            RulesSection(controller: controller, rules: $settings.configuration.rules)
        }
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
