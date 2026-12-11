import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum SettingsSection: String, CaseIterable, Identifiable {
    case voice
    case passwords
    case quota
    case audio
    case diagnostics

    var id: String { rawValue }
}

/// 设置窗口：原生侧边栏导航 + 分组表单详情页，控件与文案样式全部走系统语义。
struct SettingsView: View {
    @State var draft: AppConfig
    var status = DevicePresentation()
    let onSave: (AppConfig) throws -> String
    let onClose: () -> Void
    var onReconnect: () -> Void = {}
    var onOpenLogs: () -> Void = { NSWorkspace.shared.open(Log.logsDir) }
    var inputSource: VoiceInputSource = .software
    var onInputSourceChange: (VoiceInputSource) -> Void = { _ in }
    var requestedSection: SettingsSection?
    var quotaMonitor: QuotaMonitor?

    @State private var section: SettingsSection
    @State private var selectedApp = ""
    @State private var feedback = ""
    @State private var failed = false
    @State private var savedDraft: AppConfig?
    @State private var manualStart = false
    @State private var manualStop = false

    init(draft: AppConfig, status: DevicePresentation = DevicePresentation(),
         initialSection: SettingsSection = .voice,
         requestedSection: SettingsSection? = nil,
         quotaMonitor: QuotaMonitor? = nil,
         onSave: @escaping (AppConfig) throws -> String, onClose: @escaping () -> Void,
         onReconnect: @escaping () -> Void = {},
         onOpenLogs: @escaping () -> Void = { NSWorkspace.shared.open(Log.logsDir) },
         inputSource: VoiceInputSource = .software,
         onInputSourceChange: @escaping (VoiceInputSource) -> Void = { _ in }) {
        _draft = State(initialValue: draft)
        _savedDraft = State(initialValue: draft)
        _section = State(initialValue: requestedSection ?? initialSection)
        _selectedApp = State(initialValue: draft.appShortcuts.first(where: { $0.name == "ChatGPT" })?.bundleID
                             ?? draft.appShortcuts.first?.bundleID ?? "")
        self.status = status; self.onSave = onSave; self.onClose = onClose
        self.onReconnect = onReconnect; self.onOpenLogs = onOpenLogs
        self.inputSource = inputSource; self.onInputSourceChange = onInputSourceChange
        self.requestedSection = requestedSection
        self.quotaMonitor = quotaMonitor
    }

    private var profileIndex: Int? { draft.appShortcuts.firstIndex { $0.bundleID == selectedApp } }
    private var profileName: String { profileIndex.map { draft.appShortcuts[$0].name } ?? "外部输入法" }
    private var usesInputMethod: Bool {
        inputSource == .inputMethod || (profileIndex.map { draft.appShortcuts[$0].inputSource == .inputMethod } ?? true)
    }

    private var key: Binding<String> {
        let targetID = selectedApp
        guard !targetID.isEmpty else { return $draft.hotkeyKey }
        return Binding(
            get: { draft.appShortcuts.first(where: { $0.bundleID == targetID })?.hotkeyKey ?? draft.hotkeyKey },
            set: { newValue in
                if let idx = draft.appShortcuts.firstIndex(where: { $0.bundleID == targetID }) {
                    draft.appShortcuts[idx].hotkeyKey = newValue
                }
            }
        )
    }

    private var mode: Binding<String> {
        let targetID = selectedApp
        guard !targetID.isEmpty else { return $draft.hotkeyMode }
        return Binding(
            get: { draft.appShortcuts.first(where: { $0.bundleID == targetID })?.hotkeyMode ?? draft.hotkeyMode },
            set: { newValue in
                if let idx = draft.appShortcuts.firstIndex(where: { $0.bundleID == targetID }) {
                    draft.appShortcuts[idx].hotkeyMode = newValue
                }
            }
        )
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 280)
        } detail: {
            detailPane
        }
        .voiceAppearance(draft.appearance)
        .frame(minWidth: 760, minHeight: 520)
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: draft) { _, _ in feedback = "" }
        .onChange(of: selectedApp) { _, _ in manualStart = false; manualStop = false }
        .onChange(of: requestedSection) { _, newValue in
            if let newValue { section = newValue }
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            Spacer().frame(height: 34)
            SidebarDeviceCard(status: status, reconnect: onReconnect)

            List(selection: $section) {
                Section("核心能力") {
                    sidebarRow(.voice, title: "语音输入", symbol: "mic.fill")
                    sidebarRow(.passwords, title: "密码填充", symbol: "key.fill",
                               activeDot: draft.passwordInput.enabled)
                    sidebarRow(.quota, title: "AI 额度", symbol: "gauge.with.dots.needle.67percent",
                               activeDot: draft.quotaMonitor.enabled)
                }
                Section("系统与设备") {
                    sidebarRow(.audio, title: "音频通道", symbol: "speaker.wave.2.fill")
                    sidebarRow(.diagnostics, title: "高级诊断", symbol: "stethoscope")
                }
            }
            .listStyle(.sidebar)

            Divider()
            HStack(spacing: 8) {
                Text("外观")
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("外观", selection: $draft.appearance) {
                    ForEach(AppAppearance.allCases) { appearance in
                        Text(appearance.title).tag(appearance)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 110)
                .help("选择跟随系统、浅色或深色；保存后同步到菜单栏面板")
            }
            .padding(12)
        }
    }

    private func sidebarRow(_ target: SettingsSection, title: String, symbol: String,
                            activeDot: Bool = false) -> some View {
        HStack(spacing: 4) {
            Label(title, systemImage: symbol)
            Spacer(minLength: 4)
            if activeDot {
                Circle()
                    .fill(Color.green)
                    .frame(width: 7, height: 7)
                    .accessibilityLabel("已开启")
            }
        }
        .tag(target)
    }

    // MARK: - Detail Router

    @ViewBuilder
    private var detailPane: some View {
        switch section {
        case .voice:
            voicePane
        case .passwords:
            PasswordSettingsView(
                config: draft.passwordInput,
                appearance: draft.appearance
            ) { passwords in
                var base = savedDraft ?? draft
                base.passwordInput = passwords
                let result = try onSave(base)
                draft.passwordInput = passwords
                savedDraft = base
                return result
            }
        case .quota:
            if let quotaMonitor {
                QuotaSettingsView(monitor: quotaMonitor, config: draft.quotaMonitor) { quotaConfig in
                    var base = savedDraft ?? draft
                    base.quotaMonitor = quotaConfig
                    let result = try onSave(base)
                    draft.quotaMonitor = quotaConfig
                    savedDraft = base
                    return result
                }
            }
        case .audio:
            audioPane
        case .diagnostics:
            diagnosticsPane
        }
    }

    // MARK: - Pane 1: Voice Input

    private var voicePane: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("输入方式", selection: Binding(get: { inputSource }, set: onInputSourceChange)) {
                        ForEach(VoiceInputSource.allCases) { source in
                            Text(source.globalTitle).tag(source)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityLabel("全局输入方式")
                    .help("全局模式：按软件独立配置，或全部软件统一使用外部输入法")
                } header: {
                    Text("语音输入")
                } footer: {
                    if inputSource == .inputMethod && profileIndex != nil {
                        Text("当前所有软件均使用外部输入法；切回「按软件配置」后，此软件的独立配置才会生效。")
                    }
                }

                Section {
                    Picker("软件", selection: $selectedApp) {
                        ForEach(draft.appShortcuts, id: \.bundleID) { profile in
                            HStack(spacing: 8) {
                                ApplicationIcon(bundleID: profile.bundleID, size: 18)
                                Text(profile.name)
                            }
                            .tag(profile.bundleID)
                        }
                        HStack(spacing: 8) {
                            ApplicationIcon(bundleID: "", size: 18)
                            Text("外部输入法")
                        }
                        .tag("")
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    .accessibilityLabel("软件")
                    .contextMenu {
                        ForEach(draft.appShortcuts, id: \.bundleID) { profile in
                            Button("移除 \(profile.name)", role: .destructive) { remove(profile.bundleID) }
                        }
                    }

                    Menu {
                        Button("ChatGPT") { addChatGPT() }
                        Button("选择其他软件…") { chooseApplication() }
                    } label: {
                        Label("添加软件", systemImage: "plus")
                    }
                    .controlSize(.small)
                } header: {
                    Text("软件")
                } footer: {
                    Text("前台为所选软件时，下方快捷键配置生效。右键软件可移除其配置。")
                }

                Section {
                    if let index = profileIndex {
                        Picker("此软件使用", selection: Binding(
                            get: { draft.appShortcuts.first(where: { $0.bundleID == selectedApp })?.inputSource ?? .software },
                            set: { newValue in
                                if let idx = draft.appShortcuts.firstIndex(where: { $0.bundleID == selectedApp }) {
                                    draft.appShortcuts[idx].inputSource = newValue
                                }
                            }
                        )) {
                            ForEach(VoiceInputSource.allCases) { source in
                                Text(source.title).tag(source)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .accessibilityLabel("此软件使用")

                        if draft.appShortcuts[index].inputSource == .inputMethod {
                            LabeledContent("外部输入法通用快捷键") {
                                Button { selectedApp = "" } label: {
                                    ShortcutKeycaps(shortcut: draft.hotkeyKey)
                                }
                                .buttonStyle(.plain)
                                .help("切换到「外部输入法」编辑通用快捷键")
                            }
                        } else {
                            shortcutRows
                        }
                    } else {
                        shortcutRows
                    }
                } header: {
                    Text(profileIndex != nil ? "\(profileName) 快捷键" : "外部输入法通用配置")
                } footer: {
                    Text(shortcutSectionFooter)
                }

                Section {
                    Button { section = .audio } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "speaker.wave.2.fill")
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(draft.outputSubstr)
                                        .fontWeight(.medium)
                                        .lineLimit(1)
                                    statusLabel(status.audioStatus,
                                                  ok: status.audioStatus == "就绪")
                                }
                                Text("请在\(usesInputMethod ? "外部输入法" : profileName)中选择同一麦克风")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Text("音频设置")
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("打开音频设置")
                } header: {
                    Text("音频通道")
                }
            }
            .formStyle(.grouped)

            Divider()
            saveFooter(showRemoveApp: !selectedApp.isEmpty)
        }
    }

    private var shortcutSectionFooter: String {
        if let index = profileIndex, draft.appShortcuts[index].inputSource == .inputMethod {
            return "微信输入法请设置相同快捷键，并将语音麦克风选为 \(draft.outputSubstr)。软件自带听写配置仍会保留。"
        }
        if profileIndex != nil {
            return "点击键帽手动编辑，或点右侧「重新录制」。"
        }
        return "用于微信输入法等外部输入法；修改这里不会切换全局输入方式。点击键帽手动编辑，或点右侧「重新录制」。"
    }

    @ViewBuilder
    private var shortcutRows: some View {
        LabeledContent("触发快捷键") {
            HStack(spacing: 8) {
                Button { manualStart = true } label: {
                    ShortcutKeycaps(shortcut: key.wrappedValue)
                }
                .buttonStyle(.plain)
                .help("点击手动编辑快捷键")
                .popover(isPresented: $manualStart) {
                    shortcutEditor("开始快捷键", value: key)
                }
                ShortcutRecorder(shortcut: key)
            }
        }

        Picker("操作方式", selection: mode) {
            Text("按住说话").tag("hold")
            Text("按下开始，松开结束").tag("tap")
            Text("仅启动，在软件内结束").tag("start")
        }

        if mode.wrappedValue == "tap", let index = profileIndex {
            let targetID = draft.appShortcuts[index].bundleID
            Toggle("自定义结束键", isOn: Binding(
                get: { draft.appShortcuts.first(where: { $0.bundleID == targetID })?.stopHotkeyKey != nil },
                set: { enabled in
                    if let idx = draft.appShortcuts.firstIndex(where: { $0.bundleID == targetID }) {
                        draft.appShortcuts[idx].stopHotkeyKey = enabled ? "" : nil
                    }
                }
            ))

            if draft.appShortcuts.first(where: { $0.bundleID == targetID })?.stopHotkeyKey != nil {
                let stop = Binding(
                    get: { draft.appShortcuts.first(where: { $0.bundleID == targetID })?.stopHotkeyKey ?? "" },
                    set: { newValue in
                        if let idx = draft.appShortcuts.firstIndex(where: { $0.bundleID == targetID }) {
                            draft.appShortcuts[idx].stopHotkeyKey = newValue
                        }
                    }
                )
                LabeledContent("结束快捷键") {
                    HStack(spacing: 8) {
                        Button { manualStop = true } label: {
                            ShortcutKeycaps(shortcut: stop.wrappedValue)
                        }
                        .buttonStyle(.plain)
                        .help("点击手动编辑结束快捷键")
                        .popover(isPresented: $manualStop) {
                            shortcutEditor("结束快捷键", value: stop)
                        }
                        ShortcutRecorder(shortcut: stop)
                    }
                }
            }
        } else if mode.wrappedValue == "start" {
            Text("松开设备按键只停止传音，请在目标软件界面内手动结束听写。")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Pane 3: Audio Settings

    private var audioPane: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("虚拟声卡名称", text: $draft.outputSubstr,
                              prompt: Text("例如 BlackHole 2ch"))
                    LabeledContent("音频通道状态") {
                        statusLabel(status.audioStatus, ok: status.audioStatus == "就绪")
                    }
                    LabeledContent("macOS 系统声音设置") {
                        Button("打开系统声音设置") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .controlSize(.small)
                    }
                } header: {
                    Text("音频通道")
                } footer: {
                    Text("将 AI Passport 语音流发送到虚拟声卡，再由目标软件或外部输入法接收识别。若目标软件跟随系统默认输入，需在系统声音设置中选择同一声卡。修改名称并保存后，音频通道会自动热切换；本应用不会主动更改系统默认扬声器或麦克风。")
                }
            }
            .formStyle(.grouped)

            Divider()
            saveFooter(showRemoveApp: false)
        }
    }

    // MARK: - Pane 4: Diagnostics

    private var diagnosticsPane: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    LabeledContent("蓝牙连接状态") {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(status.color)
                                .frame(width: 7, height: 7)
                            Text(status.status)
                                .fontWeight(.medium)
                                .foregroundStyle(status.color)
                                .lineLimit(1)
                        }
                        .accessibilityLabel(status.status)
                    }
                    LabeledContent("音频输出状态") {
                        statusLabel(status.audioStatus, ok: status.audioStatus == "就绪")
                    }
                    LabeledContent("实时输入音量") {
                        Text(status.inputLevel)
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("连接状态")
                }

                Section {
                    LabeledContent("运行日志目录") {
                        HStack(spacing: 8) {
                            Text(Log.logsDir.path)
                                .font(.system(.body, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(Log.logsDir.path)
                            Button("打开日志", action: onOpenLogs)
                                .controlSize(.small)
                        }
                    }
                    LabeledContent("配置文件") {
                        HStack(spacing: 8) {
                            Text(Log.configFile.path)
                                .font(.system(.body, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(Log.configFile.path)
                            Button("打开配置文件") { NSWorkspace.shared.open(Log.configFile) }
                                .controlSize(.small)
                        }
                    }
                    LabeledContent("蓝牙连接") {
                        HStack(spacing: 8) {
                            Text("手动断开并重新扫描 passport-voice")
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .help("手动断开并重新扫描 passport-voice")
                            Button("重新连接", action: onReconnect)
                                .controlSize(.small)
                        }
                    }
                } header: {
                    Text("日志与配置")
                } footer: {
                    Text("查看蓝牙连接与音频链路实时健康状态，或快速打开日志与配置文件排障。")
                }
            }
            .formStyle(.grouped)

            Divider()
            saveFooter(showRemoveApp: false)
        }
    }

    // MARK: - Shared Helpers

    private func statusLabel(_ text: String, ok: Bool) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(ok ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
            Text(text)
                .fontWeight(.medium)
                .foregroundStyle(ok ? Color.green : Color.orange)
                .lineLimit(1)
        }
        .accessibilityLabel(text)
    }

    private func saveFooter(showRemoveApp: Bool) -> some View {
        HStack(spacing: 10) {
            if !feedback.isEmpty {
                Label(feedback, systemImage: failed ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                    .font(.callout)
                    .fontWeight(.medium)
                    .foregroundStyle(failed ? Color.orange : Color.green)
                    .lineLimit(1)
                    .help(feedback)
            } else if savedDraft != draft {
                Text("有未保存的更改")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if showRemoveApp {
                Button("移除 \(profileName)", role: .destructive) { remove(selectedApp) }
                    .controlSize(.small)
            }
            Button("保存更改") { save() }
                .buttonStyle(.borderedProminent)
                .disabled(savedDraft == draft)
                .keyboardShortcut("s", modifiers: .command)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    private func shortcutEditor(_ title: String, value: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            TextField("快捷键", text: value, prompt: Text("例如 cmd+shift+d"))
                .textFieldStyle(.roundedBorder)
                .frame(width: 240)
            Text("支持 cmd、shift、ctrl、option 和普通键，以 + 连接。")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("完成") { manualStart = false; manualStop = false }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
    }

    // MARK: - Actions

    private func addChatGPT() {
        add(.chatGPT(bundleID: Bundle(path: "/Applications/ChatGPT.app")?.bundleIdentifier ?? "com.openai.codex"))
    }

    private func chooseApplication() {
        let panel = NSOpenPanel()
        panel.title = "选择要配置语音快捷键的软件"
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let bundle = Bundle(url: url), let bundleID = bundle.bundleIdentifier else { return }
        let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? url.deletingPathExtension().lastPathComponent
        add(AppShortcut(bundleID: bundleID, name: name, hotkeyKey: "f9", hotkeyMode: "tap"))
    }

    private func add(_ profile: AppShortcut) {
        if !draft.appShortcuts.contains(where: { $0.bundleID == profile.bundleID }) {
            draft.appShortcuts.append(profile)
        }
        selectedApp = profile.bundleID
    }

    private func remove(_ bundleID: String) {
        if selectedApp == bundleID { selectedApp = "" }
        draft.appShortcuts.removeAll { $0.bundleID == bundleID }
    }

    private func save() {
        do {
            feedback = try onSave(draft)
            savedDraft = draft
            failed = false
        } catch {
            feedback = error.localizedDescription
            failed = true
        }
    }
}
