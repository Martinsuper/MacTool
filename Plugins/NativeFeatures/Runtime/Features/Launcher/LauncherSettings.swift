#if MACTOOL_FEATURE_LAUNCHER || MACTOOL_UI_TEST_HOST
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct LauncherAppListView: View {
    let controller: LauncherController

    @State private var importing = false

    var body: some View {
        @Bindable var controller = controller
        MTSettingsSection("应用与快捷键", footer: "使用全局快捷键启动应用，在同一应用处于前台时按下快捷键可将它隐藏。") {
            if let error = controller.readError {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if controller.targets.isEmpty {
                Text("添加常用应用后，可以为它们设置快捷键。").foregroundStyle(.secondary)
            }
            ForEach(Array(controller.targets.enumerated()), id: \.element.id) { index, target in
                HStack(spacing: 8) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: target.location.path))
                        .resizable().frame(width: 24, height: 24)
                    Text(target.name).lineLimit(1).help(target.location.path)
                    Spacer(minLength: 5)
                    HotkeyRecorder(name: target.hotkey)
                    Button { controller.move(target, by: -1) } label: { Image(systemName: "chevron.up") }
                        .disabled(index == 0).help("向上移动")
                    Button { controller.move(target, by: 1) } label: { Image(systemName: "chevron.down") }
                        .disabled(index == controller.targets.count - 1).help("向下移动")
                    Button(role: .destructive) { controller.remove(target) } label: {
                        Image(systemName: "minus.circle")
                    }
                    .help("移除应用")
                }
                .disabled(controller.readError != nil)
            }
            Button("添加应用…") { importing = true }
                .disabled(controller.readError != nil)
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.applicationBundle], allowsMultipleSelection: true) { result in
            switch result {
            case let .success(urls): controller.add(urls)
            case let .failure(error): controller.operationError = error.localizedDescription
            }
        }
        .alert("应用启动器", isPresented: Binding(
            get: { controller.operationError != nil },
            set: { if !$0 { controller.operationError = nil } }
        )) {
            Button("确定", role: .cancel) { controller.operationError = nil }
        } message: {
            Text(controller.operationError ?? "")
        }
    }
}

struct LauncherGeneralView: View {
    let controller: LauncherController

    @AppStorage("EnableShortcut") private var hotkeysEnabled = true
    @AppStorage("EnableDeactivateKey") private var pauseEnabled = false
    @AppStorage("DeactivateKey") private var modifier = 0
    @AppStorage("DelayInterval") private var delay = 1.0

    var body: some View {
        MTSettingsSection("全局快捷键") {
            Toggle("启用应用启动快捷键", isOn: $hotkeysEnabled)
                .onChange(of: hotkeysEnabled) { controller.refreshShortcuts() }
        }
        MTSettingsSection("临时停用", footer: "短时间内连续按两次所选修饰键，快捷键会在设定的延时后恢复。") {
            Toggle("双击修饰键时暂停快捷键", isOn: $pauseEnabled)
                .onChange(of: pauseEnabled) { controller.updateDeactivateMonitor() }
            Picker("修饰键", selection: $modifier) {
                ForEach(LauncherController.modifiers.indices, id: \.self) { index in
                    Text(LauncherController.modifiers[index].label).tag(index)
                }
            }
            Slider(value: $delay, in: 0.1...2, step: 0.1) {
                Text("恢复延时")
            } minimumValueLabel: {
                Text("0.1 秒")
            } maximumValueLabel: {
                Text("2 秒")
            }
            Text(delay.formatted(.number.precision(.fractionLength(1))) + " 秒").foregroundStyle(.secondary)
        }
        .disabled(!hotkeysEnabled)
    }
}

#endif
