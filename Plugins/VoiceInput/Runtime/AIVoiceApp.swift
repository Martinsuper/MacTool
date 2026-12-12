import AppKit
import PluginSDK
import SwiftUI
import UserNotifications

private enum AppCommands {
    static let openSettings = Notification.Name("com.folo.voice-input.open-settings")
}

enum TrayPhase: Equatable {
    case waitingDevice
    case connecting
    case connected
    case recording
    case bluetoothIssue(String)
    case audioIssue(String)
}

// 插件形态：入口见 VoiceInputPluginMain（RPC 进程入口），此处无 @main App。
// PanelView / TrayIconLabel / SettingsHostView 保留编译、阶段三接 NSPanel 时装配。

// MARK: - 菜单栏图标（SF Symbols 模板渲染 + 状态圆点，录音时脉冲）

struct TrayIconLabel: View {
    let phase: TrayPhase

    private var symbolName: String {
        switch phase {
        case .waitingDevice, .connecting: return "mic"
        case .connected: return "mic.fill"
        case .recording: return "waveform"
        case .bluetoothIssue, .audioIssue: return "mic.slash"
        }
    }

    private var dotColor: Color {
        switch phase {
        case .waitingDevice, .connecting: return .gray
        case .connected: return .green
        case .recording: return .red
        case .bluetoothIssue, .audioIssue: return .orange
        }
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Image(systemName: symbolName)
                .font(.system(size: 14, weight: .medium))
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.pulse, options: .repeating, isActive: phase == .recording)
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)
                .offset(x: 7, y: 6)
        }
        .animation(.easeInOut(duration: 0.2), value: phase)
    }
}

// MARK: - 面板（macOS 控制中心磁贴风格）

struct PanelView: View {
    @ObservedObject var app: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Card 1: Hardware Status
            SettingsCard(padding: 11) {
                HStack(spacing: 10) {
                    if app.phase == .recording {
                        SidebarIconBadge.red("waveform", size: 36)
                    } else {
                        SidebarIconBadge.blue("mic.fill", size: 36)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("AI Passport")
                            .font(.system(size: 14.5, weight: .semibold))
                            .lineLimit(1)
                        HStack(spacing: 5) {
                            Circle()
                                .fill(app.devicePresentation.color)
                                .frame(width: 6, height: 6)
                            Text(app.devicePresentation.status)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(app.devicePresentation.color)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                    if app.phase == .recording {
                        Text(app.recordingText)
                            .font(.system(size: 17, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.red)
                    }
                }
            }

            // Global input source segmented switch
            Picker("输入方式", selection: Binding(get: { app.inputSource }, set: { app.selectInputSource($0) })) {
                ForEach(VoiceInputSource.allCases) { source in
                    Text(source.globalTitle).tag(source)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .help("随时切换，不会删除已保存的软件快捷键")

            // Card 2: Active Input & Password Fill Status
            SettingsCard {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        ApplicationIcon(bundleID: app.activeShortcut.bundleID, size: 19)
                        Text(app.activeShortcut.name)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text("当前输入")
                            .font(.system(size: 10.5))
                            .foregroundStyle(VoiceTheme.secondary)
                    }
                    HStack(spacing: 8) {
                        ShortcutKeycaps(shortcut: app.activeShortcut.hotkeyKey, compact: true)
                        Spacer(minLength: 4)
                        Text(app.activeShortcut.hotkeyMode == "start" ? "松开停止传音" : "按住 ▲ 说话")
                            .font(.system(size: 11))
                            .foregroundStyle(VoiceTheme.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)

                VoiceTheme.divider

                Button { app.openConfig(section: .passwords) } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "key.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(app.passwordFillEnabled ? VoiceTheme.statusAmber : VoiceTheme.secondary)
                        Text("长按 OK 密码填充")
                            .font(.system(size: 11.5))
                            .foregroundStyle(VoiceTheme.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if app.passwordFillEnabled {
                            StatusPill(text: "已开启 · \(app.passwordProfileCount) 项", color: VoiceTheme.statusGreen)
                        } else {
                            Text("未开启")
                                .font(.system(size: 11))
                                .foregroundStyle(VoiceTheme.secondary)
                        }
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(VoiceTheme.secondary.opacity(0.75))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if app.quotaMonitor.config.enabled {
                MenuBarQuotaCard(monitor: app.quotaMonitor) {
                    app.openConfig(section: .quota)
                }
            }

            if !app.hint.isEmpty {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.orange)
                        .padding(.top, 1)
                    Text(app.hint)
                        .font(.system(size: 11.5))
                        .foregroundStyle(VoiceTheme.text)
                        .lineLimit(3)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }

            // Action Tile Buttons
            HStack(spacing: 8) {
                panelTileButton(title: "偏好设置", systemImage: "gearshape.fill") {
                    app.openConfig(section: .voice)
                }
                panelTileButton(title: "重新连接", systemImage: "arrow.clockwise") {
                    app.reconnect()
                }
            }

            // Footer utilities
            HStack {
                Button("查看日志", action: app.openLogs)
                Spacer()
                Button(action: app.quit) {
                    HStack(spacing: 4) {
                        Text("退出")
                        Image(systemName: "power")
                    }
                }
                .help("退出 AI语音输入")
            }
            .buttonStyle(.plain)
            .font(.system(size: 11.5))
            .foregroundStyle(VoiceTheme.secondary)
            .padding(.horizontal, 4)
            .padding(.top, 2)
        }
        .padding(14)
        .foregroundStyle(VoiceTheme.text)
        .background(VoiceTheme.background)
        .tint(VoiceTheme.accent)
        .voiceAppearance(app.appearanceMode)
    }

    private func panelTileButton(title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(VoiceTheme.accent)
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 34)
            .background(VoiceTheme.card, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(VoiceTheme.cardBorder, lineWidth: 1)
            }
            .shadow(color: VoiceTheme.cardShadow, radius: 2, x: 0, y: 1)
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

struct SettingsHostView: View {
    @ObservedObject var app: AppState
    let draft: AppConfig
    let onSave: (AppConfig) throws -> String
    let onClose: () -> Void
    var body: some View {
        SettingsView(draft: draft, status: app.devicePresentation,
                     initialSection: app.requestedSettingsSection,
                     requestedSection: app.requestedSettingsSection,
                     quotaMonitor: app.quotaMonitor,
                     onSave: onSave, onClose: onClose,
                     onReconnect: app.reconnect, onOpenLogs: app.openLogs,
                     inputSource: app.inputSource, onInputSourceChange: app.selectInputSource)
    }
}

// MARK: - 状态与逻辑

/// 前台也展示通知：菜单栏应用常驻后台，系统默认不弹 banner，须显式放行。
final class ForegroundNotifier: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

@MainActor
final class AppState: ObservableObject {
    @Published private(set) var phase: TrayPhase = .waitingDevice
    @Published private(set) var hint = ""
    @Published private(set) var recordingSeconds = 0

    @Published private(set) var audioRoute: String
    @Published private(set) var audioStatus = "正在初始化"
    @Published private(set) var inputLevel = "等待语音"
    @Published private(set) var deviceInfo = "—"
    @Published private(set) var hotkeyText: String
    @Published private(set) var appearanceMode: AppAppearance = .system
    @Published private(set) var inputSource: VoiceInputSource = .software
    @Published private(set) var passwordFillEnabled = false
    @Published private(set) var passwordProfileCount = 0
    @Published private(set) var requestedSettingsSection: SettingsSection = .voice
    @Published private(set) var activeShortcut = AppShortcut(bundleID: "", name: "外部输入法", hotkeyKey: "f9", hotkeyMode: "hold")
    private var linkConnected = false
    private var audioReady = false
    private var recordingClock = RecordingClock()
    private var config: AppConfig!
    private var configMtime: Date?
    private var pendingConfigApply: AppConfig?
    private var keepAlive: NSObjectProtocol?
    private let notifier = ForegroundNotifier()

    private var forwarder: Forwarder?
    let quotaMonitor: QuotaMonitor
    private var recordingTimer: Task<Void, Never>?
    private var configTimer: Timer?
    private var settingsWindow: NSWindow?
    private var settingsRequestObserver: NSObjectProtocol?
    private let settingsOnly = CommandLine.arguments.contains("--settings-only")

    /// 插件化拆分：init 只做配置加载与对象构造（不启监听、不请求权限）；
    /// 一切副作用（保活、辅助功能授权、通知、Watcher、BLE/音频启动）进 start()，
    /// 由 VoiceInputInstance 在宿主 activate 时调用；stop() 为其逆操作。
    init() {
        Log.redirectStdoutIfBundled()
        Log.line("[app] AI语音输入 1.5.0 protocol=2（插件形态）")
        let loaded = AppConfig.load()
        config = loaded
        quotaMonitor = QuotaMonitor(config: loaded.quotaMonitor)
        appearanceMode = loaded.appearance
        inputSource = loaded.inputSource
        passwordFillEnabled = loaded.passwordInput.enabled
        passwordProfileCount = loaded.passwordInput.profiles.count
        configMtime = AppConfig.modificationDate()
        Log.line("[config] 快捷键 \(loaded.hotkeyKey)/\(loaded.hotkeyMode)，声卡匹配「\(loaded.outputSubstr)」")
        audioRoute = loaded.outputSubstr
        hotkeyText = Self.formatHotkey(loaded)
        activeShortcut = loaded.shortcut(for: ShortcutApplication.current())

        let forwarder = Forwarder(config: loaded)
        self.forwarder = forwarder
        quotaMonitor.onFirmwarePayloadsChanged = { [weak forwarder] payloads in
            forwarder?.setQuotaPayloads(payloads)
        }
        forwarder.setQuotaPayloads(quotaMonitor.currentFirmwarePayloads)
        forwarder.onPhase = { [weak self] phase in
            DispatchQueue.main.async { self?.handlePhase(phase) }
        }
        forwarder.onRecording = { [weak self] recording in
            DispatchQueue.main.async { self?.handleRecording(recording) }
        }
        forwarder.onDiagnostics = { [weak self] health, error in
            DispatchQueue.main.async { self?.handleDiagnostics(health, error: error) }
        }
    }

    private var running = false

    /// 启停接管点：宿主 activate 时调用。幂等（重复 start 无副作用）。
    func start() {
        guard !running else { return }
        running = true
        settingsRequestObserver = DistributedNotificationCenter.default().addObserver(
            forName: AppCommands.openSettings, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.openConfig() }
            }
        /* 菜单栏应用常被 App Nap 挂起，BLE 定时器与重连循环随之停摆；常驻保活。 */
        keepAlive = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep], reason: "BLE 语音链路保活")
        if let forwarder, !forwarder.hotkeyReady { AccessibilityPermission.ensure() }
        setupNotificationsIfNeeded()
        startConfigWatcher()
        quotaMonitor.start()
        forwarder?.start()
    }

    /// 停机：宿主 deactivate 时调用（幂等）。插件进程存活与否由宿主 EOF 决定，
    /// 此处只停业务（断 BLE、停音频、停配额探针、关监听），不终止应用。
    func stop() {
        guard running else { return }
        running = false
        recordingTimer?.cancel()
        recordingTimer = nil
        configTimer?.invalidate()
        configTimer = nil
        if let observer = settingsRequestObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            settingsRequestObserver = nil
        }
        quotaMonitor.stop()
        forwarder?.shutdown()
        if let token = keepAlive {
            ProcessInfo.processInfo.endActivity(token)
            keepAlive = nil
        }
    }

    /// 声明式设置读面（供 SettingsMirrorSync 经 context.settings 同步）：
    /// 仅 appearance/inputSource/notifyLinkChanges 三项标量，其余键返回 nil。
    func declarativeSettingValue(for key: String) -> JSONValue? {
        guard let config else { return nil }
        switch key {
        case "appearance": return .string(config.appearance.rawValue)
        case "inputSource": return .string(config.inputSource.rawValue)
        case "notifyLinkChanges": return .bool(config.notifyLinkChanges)
        default: return nil
        }
    }

    // MARK: - 宿主管理（manage 命令）

    /// 宿主管理协议：默认快捷键与应用快捷键列表进宿主；密码条目（钥匙串凭据）
    /// 与配额凭据仍只在插件窗口。变更走与设置窗口相同的「整份校验保存 + 热生效」路径。
    func manage(_ request: PluginManagementRequest) -> JSONValue {
        guard let config else { return PluginManagementDescriptor.failure("配置尚未加载") }
        switch request.operation {
        case .describe:
            return managementDescriptor(config).jsonValue
        case .action:
            return performManagementAction(request.actionID)
        case .upsert:
            return upsertManagement(request)
        case .remove:
            return removeManagement(request)
        case .move:
            return PluginManagementDescriptor.failure("此列表不支持排序")
        case .setHotkey:
            return PluginManagementDescriptor.failure("快捷键请在列表中编辑")
        }
    }

    private func managementDescriptor(_ config: AppConfig) -> PluginManagementDescriptor {
        let modeTitles = ["hold": "按住说话", "tap": "点击切换", "start": "仅触发开始"]
        let modeField = PluginManagementField(
            key: "hotkeyMode", title: "触发模式", kind: .enumeration, required: true,
            enumValues: [.string("hold"), .string("tap"), .string("start")], enumTitles: modeTitles
        )
        let sourceField = PluginManagementField(
            key: "inputSource", title: "输入来源", kind: .enumeration, required: true,
            enumValues: [.string("software"), .string("input_method")],
            enumTitles: ["software": "软件自带听写", "input_method": "外部输入法"]
        )
        // 状态精简：删音频（与设备状态同叙事）、当前快捷键（下方默认快捷键列表
        // 摘要重复）、密码填充条目（去插件窗的指路牌，与打开设置操作重复）、
        // AI 额度总览（三家分行已在，且总览仅为标题槽备选行，页内不再成卡）。
        return PluginManagementDescriptor(
            status: [
                .init(key: "phase", label: "设备状态", value: primaryTitle),
                .init(key: "device", label: "设备", value: deviceInfo),
                .init(key: "quotaGPT", label: "GPT 额度", value: quotaValueText(for: quotaMonitor.gpt),
                      fraction: quotaFraction(for: quotaMonitor.gpt), fractions: quotaFractions(for: quotaMonitor.gpt),
                      fractionLabels: quotaFractionLabels(for: quotaMonitor.gpt),
                      fractionResetTexts: quotaFractionResetTexts(for: quotaMonitor.gpt), iconLabel: "GPT"),
                .init(key: "quotaAntigravity", label: "Gemini 额度", value: quotaValueText(for: quotaMonitor.antigravity),
                      fraction: quotaFraction(for: quotaMonitor.antigravity), fractions: quotaFractions(for: quotaMonitor.antigravity),
                      fractionLabels: quotaFractionLabels(for: quotaMonitor.antigravity),
                      fractionResetTexts: quotaFractionResetTexts(for: quotaMonitor.antigravity), iconLabel: "Gemini"),
                .init(key: "quotaOpenCodeGo", label: "OpenCode Go 额度", value: quotaValueText(for: quotaMonitor.opencodeGo),
                      fraction: quotaFraction(for: quotaMonitor.opencodeGo), fractions: quotaFractions(for: quotaMonitor.opencodeGo),
                      fractionLabels: quotaFractionLabels(for: quotaMonitor.opencodeGo),
                      fractionResetTexts: quotaFractionResetTexts(for: quotaMonitor.opencodeGo), iconLabel: "OpenCode")
            ],
            // 「打开插件设置…」不再列为动作：宿主详情页头已由清单 settings 命令
            // 通用呈现该入口（performManagementAction 里 openSettings 分支保留兼容）。
            actions: [
                .init(key: "reconnect", title: "重新连接设备")
            ],
            lists: [
                PluginManagementList(
                    key: "defaultHotkey", title: "默认快捷键",
                    fields: [
                        .init(key: "hotkeyKey", title: "快捷键", kind: .keySpec, required: true),
                        modeField
                    ],
                    items: [PluginManagementItem(id: "default", values: [
                        "hotkeyKey": .string(config.hotkeyKey),
                        "hotkeyMode": .string(config.hotkeyMode)
                    ])],
                    canUpdate: true, summaryKeys: ["hotkeyKey", "hotkeyMode"]
                ),
                PluginManagementList(
                    key: "appShortcuts", title: "应用快捷键",
                    fields: [
                        .init(key: "bundleID", title: "应用标识", kind: .string, required: true),
                        .init(key: "name", title: "名称", kind: .string, required: true),
                        .init(key: "hotkeyKey", title: "快捷键", kind: .keySpec, required: true),
                        modeField,
                        .init(key: "stopHotkeyKey", title: "停止快捷键（点击模式）", kind: .keySpec,
                              visibleWhen: .init(field: "hotkeyMode", equals: .string("tap"))),
                        sourceField
                    ],
                    items: config.appShortcuts.map { shortcut in
                        PluginManagementItem(id: shortcut.bundleID, values: [
                            "bundleID": .string(shortcut.bundleID),
                            "name": .string(shortcut.name),
                            "hotkeyKey": .string(shortcut.hotkeyKey),
                            "hotkeyMode": .string(shortcut.hotkeyMode),
                            "stopHotkeyKey": shortcut.stopHotkeyKey.map { .string($0) } ?? .null,
                            "inputSource": .string(shortcut.inputSource.rawValue)
                        ])
                    },
                    canCreate: true, canUpdate: true, canDelete: true,
                    createTitle: "添加应用快捷键", summaryKeys: ["name", "hotkeyKey"],
                    emptyText: "暂无应用快捷键"
                )
            ]
        )
    }

    /// 单家额度行值：额度未开启/不可用用短文案；可用时报全部窗口里剩余最低的百分比。
    private func quotaValueText(for snapshot: ProviderQuotaSnapshot) -> String {
        guard quotaMonitor.config.enabled else { return "未开启" }
        guard let lowest = lowestRemainingPercent(of: snapshot) else {
            return snapshot.provider.unavailableShortLabel
        }
        return "剩余 \(lowest)%"
    }

    /// 单行 fraction（0...1）：该家全部窗口剩余最低值；不可用/未开启为 nil（宿主回退图标）。
    private func quotaFraction(for snapshot: ProviderQuotaSnapshot) -> Double? {
        lowestRemainingPercent(of: snapshot).map { Double($0) / 100 }
    }

    /// 多层圆环层值（外→内：5 小时 / 7 天 / 30 天窗口的剩余比例，跨池该窗口取最低；无此窗口 -1）。
    private func quotaFractions(for snapshot: ProviderQuotaSnapshot) -> [Double]? {
        guard quotaMonitor.config.enabled, snapshot.status.isUsable, !snapshot.pools.isEmpty else { return nil }
        func layer(_ values: [Int]) -> Double {
            values.min().map { Double($0) / 100 } ?? -1
        }
        let layers = [
            layer(snapshot.pools.compactMap(\.fiveHour).map(\.remainingPercent)),
            layer(snapshot.pools.compactMap(\.sevenDay).map(\.remainingPercent)),
            layer(snapshot.pools.compactMap(\.thirtyDay).map(\.remainingPercent))
        ]
        return layers.contains(where: { $0 >= 0 }) ? layers : nil
    }

    /// 多层圆环层标签（与 quotaFractions 同序；无层数据时为 nil 与层数组同条件）。
    private func quotaFractionLabels(for snapshot: ProviderQuotaSnapshot) -> [String]? {
        quotaFractions(for: snapshot) == nil ? nil : ["5 小时", "7 天", "30 天"]
    }

    /// 多层到期文案（与 quotaFractions 同序；与层值同源取剩余最低窗口，
    /// 平局取最早重置）。5 小时仅相对时间，7/30 天为绝对+相对。
    /// 无层数据时为 nil；某层无窗口时为空串占位。
    private func quotaFractionResetTexts(for snapshot: ProviderQuotaSnapshot) -> [String]? {
        guard quotaFractions(for: snapshot) != nil else { return nil }
        func text(for windows: [QuotaWindow], includeDate: Bool) -> String {
            guard let chosen = windows.min(by: { a, b in
                if a.remainingPercent != b.remainingPercent {
                    return a.remainingPercent < b.remainingPercent
                }
                return (a.resetAt ?? .distantFuture) < (b.resetAt ?? .distantFuture)
            }) else { return "" }
            return includeDate ? chosen.resetDisplayText() : chosen.resetShortText()
        }
        return [
            text(for: snapshot.pools.compactMap(\.fiveHour), includeDate: false),
            text(for: snapshot.pools.compactMap(\.sevenDay), includeDate: true),
            text(for: snapshot.pools.compactMap(\.thirtyDay), includeDate: true)
        ]
    }

    private func lowestRemainingPercent(of snapshot: ProviderQuotaSnapshot) -> Int? {
        guard snapshot.status.isUsable, !snapshot.pools.isEmpty else { return nil }
        return snapshot.pools
            .flatMap { [$0.fiveHour, $0.sevenDay, $0.thirtyDay] }
            .compactMap { $0?.remainingPercent }
            .min()
    }

    private func performManagementAction(_ id: String?) -> JSONValue {
        guard let config else { return PluginManagementDescriptor.failure("配置尚未加载") }
        switch id {
        case "reconnect":
            reconnect()
            return managementDescriptor(config).jsonValue(message: "已尝试重新连接设备。")
        case "openSettings":
            openConfig()
            return managementDescriptor(config).jsonValue
        default:
            return PluginManagementDescriptor.failure("未知动作")
        }
    }

    private func saveManagedConfig(_ mutate: (inout AppConfig) -> Void) -> JSONValue {
        guard let current = config else { return PluginManagementDescriptor.failure("配置尚未加载") }
        var updated = current
        do {
            if FileManager.default.fileExists(atPath: Log.configFile.path) {
                updated = try JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: Log.configFile))
            }
        } catch {
            return PluginManagementDescriptor.failure("现有配置文件格式不正确，请先修复后再保存")
        }
        mutate(&updated)
        do {
            try updated.save()
        } catch {
            return PluginManagementDescriptor.failure(error.localizedDescription)
        }
        configMtime = AppConfig.modificationDate()
        acceptConfig(updated)
        return managementDescriptor(updated).jsonValue
    }

    private func upsertManagement(_ request: PluginManagementRequest) -> JSONValue {
        func text(_ key: String) -> String {
            if case .string(let s)? = request.itemValues[key] { return s }
            return ""
        }
        switch request.listID {
        case "defaultHotkey":
            let key = text("hotkeyKey").trimmingCharacters(in: .whitespacesAndNewlines)
            let mode = text("hotkeyMode")
            guard !key.isEmpty, ["hold", "tap", "start"].contains(mode) else {
                return PluginManagementDescriptor.failure("快捷键或模式不完整")
            }
            return saveManagedConfig { $0.hotkeyKey = key; $0.hotkeyMode = mode }
        case "appShortcuts":
            let bundleID = text("bundleID").trimmingCharacters(in: .whitespacesAndNewlines)
            let name = text("name").trimmingCharacters(in: .whitespacesAndNewlines)
            let key = text("hotkeyKey").trimmingCharacters(in: .whitespacesAndNewlines)
            let mode = text("hotkeyMode")
            guard !bundleID.isEmpty, !name.isEmpty, !key.isEmpty,
                  ["hold", "tap", "start"].contains(mode) else {
                return PluginManagementDescriptor.failure("应用快捷键字段不完整")
            }
            let stop = text("stopHotkeyKey").trimmingCharacters(in: .whitespacesAndNewlines)
            let source = VoiceInputSource(rawValue: text("inputSource")) ?? .software
            let shortcut = AppShortcut(
                bundleID: bundleID, name: name, hotkeyKey: key, hotkeyMode: mode,
                stopHotkeyKey: stop.isEmpty ? nil : stop, inputSource: source
            )
            return saveManagedConfig { config in
                if let oldID = request.itemID {
                    config.appShortcuts.removeAll { $0.bundleID == oldID }
                }
                config.appShortcuts.append(shortcut)
            }
        default:
            return PluginManagementDescriptor.failure("未知列表")
        }
    }

    private func removeManagement(_ request: PluginManagementRequest) -> JSONValue {
        guard request.listID == "appShortcuts", let bundleID = request.itemID else {
            return PluginManagementDescriptor.failure("条目不存在")
        }
        return saveManagedConfig { $0.appShortcuts.removeAll { $0.bundleID == bundleID } }
    }

    /// 声明式设置写面：整份配置校验保存（save 合并保留其他客户端字段），
    /// 成功才更新内存配置；失败保持原配置并记录一行，绝不写坏文件。
    /// 落盘后由既有 mtime 热生效轮询应用到监听器与界面（录音中延后生效）。
    func setDeclarativeSetting(_ key: String, _ value: JSONValue) {
        guard let current = config else { return }
        var copy = current
        switch key {
        case "appearance":
            guard case .string(let raw) = value, let appearance = AppAppearance(rawValue: raw) else { return }
            copy.appearance = appearance
        case "inputSource":
            guard case .string(let raw) = value, let source = VoiceInputSource(rawValue: raw) else { return }
            copy.inputSource = source
        case "notifyLinkChanges":
            guard case .bool(let flag) = value else { return }
            copy.notifyLinkChanges = flag
        default:
            return
        }
        do {
            try copy.save()
            config = copy
        } catch {
            Log.line("[config] 声明式设置写入失败（\(key)）：\(error)")
        }
    }

    var primaryTitle: String {
        switch phase {
        case .waitingDevice: return "等待设备"
        case .connecting: return "正在连接"
        case .connected: return "AI Passport"
        case .recording: return "录音中"
        case .bluetoothIssue: return "蓝牙不可用"
        case .audioIssue: return "音频未就绪"
        }
    }

    var secondaryTitle: String {
        switch phase {
        case .waitingDevice: return "设备开机后自动连接"
        case .connecting: return "正在扫描 passport-voice"
        case .connected: return "已连接 · 按住 ▲ 说话"
        case .recording: return "语音识别进行中"
        case .bluetoothIssue(let msg), .audioIssue(let msg): return msg
        }
    }

    var stateValue: String {
        switch phase {
        case .waitingDevice: return "等待设备"
        case .connecting: return "连接中"
        case .connected: return "已连接"
        case .recording: return "录音中"
        case .bluetoothIssue: return "不可用"
        case .audioIssue: return "连接正常 · 音频恢复中"
        }
    }

    var stateDotColor: Color {
        switch phase {
        case .waitingDevice, .connecting: return .gray
        case .connected: return .green
        case .recording: return .red
        case .bluetoothIssue, .audioIssue: return .orange
        }
    }

    var devicePresentation: DevicePresentation {
        let kind: DevicePresentation.Kind
        let status: String
        switch phase {
        case .connected: kind = .connected; status = "设备已连接"
        case .recording: kind = .recording; status = "正在录音"
        case .bluetoothIssue, .audioIssue: kind = .issue; status = stateValue
        case .waitingDevice, .connecting: kind = .waiting; status = stateValue
        }
        let detail = phase == .connected ? "蓝牙连接 · 音频通道就绪" : secondaryTitle
        return DevicePresentation(kind: kind, status: status, detail: detail,
                                  audioStatus: audioStatus, inputLevel: inputLevel)
    }

    var recordingText: String {
        String(format: "%02d:%02d", recordingSeconds / 60, recordingSeconds % 60)
    }

    func reconnect() { forwarder?.reconnect() }

    func selectInputSource(_ source: VoiceInputSource) {
        do {
            // Change only the global override; keep all app profiles and other settings.
            var updated = config!
            if FileManager.default.fileExists(atPath: Log.configFile.path) {
                updated = try JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: Log.configFile))
            }
            updated.inputSource = source
            try updated.save()
            configMtime = AppConfig.modificationDate()
            acceptConfig(updated)
        } catch {
            hint = "切换输入方式失败：\(error.localizedDescription)"
        }
    }

    func openLogs() {
        try? FileManager.default.createDirectory(at: Log.logsDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(Log.logsDir)
    }

    func openConfig(section: SettingsSection = .voice) {
        requestedSettingsSection = section
        if let window = settingsWindow, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = SettingsHostView(app: self, draft: config, onSave: { [weak self] draft in
            guard let self else { throw SettingsError.invalid("设置窗口已关闭") }
            return try self.saveSettings(draft)
        }, onClose: { [weak self] in self?.settingsWindow?.close() })
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = "AI语音输入 · 设置"
        VoiceTheme.configure(window)
        window.isReleasedWhenClosed = false
        window.center()
        settingsWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func saveSettings(_ draft: AppConfig) throws -> String {
        // Preserve other fields changed externally while this editor was open.
        var updated = config!
        if FileManager.default.fileExists(atPath: Log.configFile.path) {
            updated = try JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: Log.configFile))
        }
        updated.hotkeyKey = draft.hotkeyKey
        updated.hotkeyMode = draft.hotkeyMode
        updated.appShortcuts = draft.appShortcuts
        updated.passwordInput = draft.passwordInput
        updated.quotaMonitor = draft.quotaMonitor
        // The global input source is saved immediately by selectInputSource;
        // this editor's older draft must not undo a menu-bar switch.
        updated.outputSubstr = draft.outputSubstr
        updated.appearance = draft.appearance
        try updated.save()
        configMtime = AppConfig.modificationDate()
        acceptConfig(updated)
        return pendingConfigApply != nil ? "已保存，将在本次录音结束后生效" : "已保存并应用"
    }

    /// 面板「退出」在插件形态下只停业务：进程生死归宿主（disable → deactivate，
    /// 宿主退出 → stdin EOF），面板按钮不得自行 terminate。
    func quit() {
        stop()
    }

    // MARK: - 配置热生效

    /// 2s 轮询 mtime（.atomic 写入会换 inode，轮询比 vnode 监听可靠）；
    /// .common 模式保证面板展开期间定时器照常触发。
    private func startConfigWatcher() {
        configTimer?.invalidate()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkConfigChange() }
        }
        configTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func checkConfigChange() {
        guard let modified = AppConfig.modificationDate(), modified != configMtime else { return }
        configMtime = modified
        let incoming = AppConfig.load(fallback: config)
        acceptConfig(incoming)
    }

    private func acceptConfig(_ incoming: AppConfig) {
        guard incoming != config else { return }
        var previousNormalized = config!
        previousNormalized.appearance = incoming.appearance
        previousNormalized.quotaMonitor = incoming.quotaMonitor
        let forwardingChanged = previousNormalized != incoming
        let quotaChanged = incoming.quotaMonitor != config.quotaMonitor
        let notificationsChanged = incoming.notifyLinkChanges != config.notifyLinkChanges
        config = incoming
        appearanceMode = incoming.appearance
        inputSource = incoming.inputSource
        passwordFillEnabled = incoming.passwordInput.enabled
        passwordProfileCount = incoming.passwordInput.profiles.count
        hotkeyText = Self.formatHotkey(incoming)
        if quotaChanged { quotaMonitor.apply(incoming.quotaMonitor) }
        if notificationsChanged && incoming.notifyLinkChanges { setupNotificationsIfNeeded() }
        guard forwardingChanged else { return }
        if forwarder?.isRecording == true {
            pendingConfigApply = incoming
            hint = "配置将在本次录音结束后生效"
        } else {
            forwarder?.apply(incoming)
            activeShortcut = forwarder?.currentShortcut ?? incoming.shortcut(for: ShortcutApplication.current())
        }
    }

    private func flushPendingConfig() {
        guard let incoming = pendingConfigApply else { return }
        pendingConfigApply = nil
        forwarder?.apply(incoming)
        activeShortcut = forwarder?.currentShortcut ?? incoming.shortcut(for: ShortcutApplication.current())
    }

    private static func formatHotkey(_ config: AppConfig) -> String {
        let modeText = config.hotkeyMode == "hold" ? "按住说话" : "点击说话"
        return "\(config.hotkeyKey.uppercased()) · \(modeText)"
    }

    // MARK: - 断连/恢复通知（notify_link_changes 开关）

    private func setupNotificationsIfNeeded() {
        guard !settingsOnly, Log.isBundled else { return } // UNUserNotificationCenter 需要 bundle 身份
        let center = UNUserNotificationCenter.current()
        center.delegate = notifier
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            if !granted { Log.line("[notify] 通知授权被拒绝，断连提醒不可用") }
        }
    }

    private func notifyLink(_ body: String) {
        guard Log.isBundled, config.notifyLinkChanges else { return }
        let content = UNMutableNotificationContent()
        content.title = "AI语音输入"
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: "link-status", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private func handlePhase(_ phase: BLELink.Phase) {
        let wasConnected = linkConnected
        switch phase {
        case .bluetoothOff(let message):
            linkConnected = false
            deviceInfo = "—"
            self.phase = .bluetoothIssue(message)
            hint = message == "蓝牙权限未授予"
                ? "系统设置 → 隐私与安全性 → 蓝牙，允许「AI语音输入」"
                : message
        case .scanning, .lost:
            linkConnected = false
            deviceInfo = "—"
            self.phase = .waitingDevice
            if hint.contains("蓝牙") { hint = "" }
        case .connecting:
            linkConnected = false
            self.phase = .connecting
            if hint.contains("蓝牙") { hint = "" }
        case .subscribed(let device):
            linkConnected = true
            deviceInfo = device
            self.phase = audioReady ? .connected : .audioIssue("正在检查音频输出")
            if hint.contains("蓝牙") { hint = "" }
        }
        /* 只在真实「已连接 → 断开」迁移时发通知，扫描期不打扰；
         * 用户主动关蓝牙（bluetoothOff）不算断连事件。 */
        if case .subscribed = phase {
            if !wasConnected { notifyLink("设备已连接，按住 ▲ 说话") }
        } else if wasConnected {
            if case .bluetoothOff = phase { /* 用户主动操作 */ }
            else { notifyLink("设备连接已断开，设备开机后自动重连") }
        }
    }

    private func handleDiagnostics(_ health: AudioHealth, error: String) {
        guard let forwarder else { return }
        hotkeyText = forwarder.shortcutDescription
        activeShortcut = forwarder.currentShortcut
        audioReady = health.ready
        audioRoute = health.route.isEmpty ? audioRoute : health.route
        audioStatus = health.ready ? "就绪" : "恢复中"
        inputLevel = health.decoded == 0 ? "等待语音" :
            String(format: "RMS %.1f%% · 削顶 %.1f%%", health.rms * 100, health.clipping * 100)
        if !forwarder.hotkeyReady {
            hint = forwarder.hotkeyIssue
            AccessibilityPermission.ensure()
        } else if !health.ready {
            hint = health.fault
        } else if pendingConfigApply != nil {
            hint = "配置将在本次录音结束后生效"
        } else { hint = error.isEmpty ? "" : "最近错误：" + error }
        if linkConnected {
            if !health.ready { phase = .audioIssue(health.fault) }
            else if phase != .recording { phase = .connected }
        }
    }

    private func handleRecording(_ recording: Bool) {
        recordingTimer?.cancel()
        if recording {
            guard linkConnected else { return }
            audioReady = true
            phase = .recording
            recordingClock.startedAt = ProcessInfo.processInfo.systemUptime
            recordingSeconds = 0
            recordingTimer = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
                    guard !Task.isCancelled, let self else { return }
                    self.recordingSeconds = self.recordingClock.seconds(at: ProcessInfo.processInfo.systemUptime)
                }
            }
        } else {
            recordingClock.startedAt = nil
            recordingSeconds = 0
            flushPendingConfig() // 录音中挂起的配置变更现在安全落地
            if linkConnected { phase = audioReady ? .connected : .audioIssue("音频正在恢复") }
            else if case .bluetoothIssue = phase { /* Preserve the actual Bluetooth error. */ }
            else if phase != .connecting { phase = .waitingDevice }
        }
    }
}
