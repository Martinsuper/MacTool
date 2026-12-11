import AppKit
import CoreTypes
import Foundation
import PluginSDK
import SwiftUI

/// 插件实例：宿主生命周期 ↔ 业务 AppState 启停、面板窗口与双跑检测。
/// - activate：先做旧配置迁移，再检测独立 App 双跑（同在运行时不启 BLE，
///   只在面板回执里给出冲突提示）；无冲突时建 AppState 并 start()。
/// - deactivate：停业务、关面板，进程由宿主 EOF 终止。
/// - 命令 open/settings：打开/切换面板、打开设置窗口（阶段三接齐）。
@MainActor
final class VoiceInputInstance: PluginModule, NativePlugin {
    private var appState: AppState?
    /// 标量设置同步层（外观/输入来源/链接通知，见 SettingsMirrorSync）：
    /// 写入经 AppState 整份校验保存，生效走既有配置热生效轮询。
    private var settingsSync: SettingsMirrorSync?
    private var panel: NSPanel?
    private var active = false
    private var standaloneConflict = false
    private let testMode = ProcessInfo.processInfo.environment["MACTOOL_PLUGIN_TEST_MODE"] == "1"

    func register(in registrar: any PluginRegistrar) throws {
        let pluginID = VoiceInputCatalog.pluginIDString
        let objectSchema = JSONSchema(types: [.object])
        for action in VoiceInputCatalog.actions {
            let definition = CommandDefinition<JSONValue, JSONValue>(
                id: try CommandID(pluginID + "." + action.id),
                inputSchema: objectSchema,
                outputSchema: objectSchema,
                effect: .localMutation)
            try registrar.command(definition, handler: VoiceInputCommand { [weak self] _ in
                guard let self else { throw PluginError.invalidState("插件已停止") }
                return try self.invoke(action.id)
            })
        }
        let manageDefinition = CommandDefinition<JSONValue, JSONValue>(
            id: try CommandID(pluginID + "." + VoiceInputCatalog.manageActionID),
            inputSchema: objectSchema, outputSchema: objectSchema, effect: .localMutation)
        try registrar.command(manageDefinition, handler: VoiceInputCommand { [weak self] input in
            guard let self else { throw PluginError.invalidState("插件已停止") }
            return try self.invokeManage(input)
        })
    }

    func activate(context: any PluginContext) async throws {
        try Task.checkCancellation()
        if !testMode {
            Self.migrateLegacyConfigIfNeeded()
            // 双跑检测：独立 App（com.folo.voice-input）在运行时，两方会争抢同一
            // BLE 服务连接。方案决议为手动二选一：提示后不启 BLE（不杀对方进程）。
            if Self.standaloneAppRunning() {
                standaloneConflict = true
                Log.line("[conflict] 检测到独立 App AI语音输入 正在运行；为免争抢同一蓝牙设备，插件暂不启动。请关掉独立 App 后重新启用插件，或改用独立 App。")
            } else {
                standaloneConflict = false
                let state = AppState()
                appState = state
                state.start()
                await attachSettings(state, context: context)
            }
        }
        active = true
    }

    func deactivate(reason: DeactivationReason) async {
        guard active else { return }
        active = false
        settingsSync?.stop()
        settingsSync = nil
        closePanel()
        appState?.stop()
        appState = nil
    }

    /// 注入宿主设置存储并启动同步：字段读写经 AppState 声明式读写面落盘。
    private func attachSettings(_ state: AppState, context: any PluginContext) async {
        typealias Field = SettingsMirrorSync.Field
        func field(_ key: String, _ kind: SettingsMirrorSync.Kind) -> Field {
            Field(
                shortKey: key, kind: kind, isPresent: { true },
                read: { state.declarativeSettingValue(for: key) },
                write: { state.setDeclarativeSetting(key, $0) }
            )
        }
        guard let sync = try? SettingsMirrorSync(
            access: context.settings,
            routeRaw: VoiceInputCatalog.settingsRouteRaw,
            fields: [
                field("appearance", .string),
                field("inputSource", .string),
                field("notifyLinkChanges", .bool)
            ],
            pollInterval: 5
        ) else { return }
        settingsSync?.stop()
        settingsSync = sync
        await sync.start()
    }

    /// 宿主管理（manage）：业务归 AppState；独立 App 双跑冲突时不启业务，
    /// 只回状态说明（不谎报可管理）。
    private func invokeManage(_ input: JSONValue) throws -> JSONValue {
        guard active else { throw PluginError.invalidState("插件未激活") }
        guard let request = PluginManagementRequest(json: input) else {
            return PluginManagementDescriptor.failure("管理请求缺少 operation")
        }
        if let state = appState {
            return state.manage(request)
        }
        return PluginManagementDescriptor(
            status: [
                .init(key: "conflict", label: "运行状态",
                      value: standaloneConflict ? "检测到独立 App 正在运行，插件未启动业务" : "插件未启动业务"),
            ]
        ).jsonValue(message: standaloneConflict ? "请关掉独立 App 后重新启用插件，再在此管理设置。" : nil)
    }

    private func invoke(_ action: String) throws -> JSONValue {
        guard active else { throw PluginError.invalidState("插件未激活") }
        guard VoiceInputCatalog.actions.contains(where: { $0.id == action }) else {
            throw PluginError.invalidState("未声明的功能命令")
        }
        var fields: [String: JSONValue] = [
            "feature": .string(VoiceInputCatalog.feature),
            "active": .bool(active),
            "testMode": .bool(testMode),
            "processID": .number(.int(Int64(ProcessInfo.processInfo.processIdentifier))),
            "conflict": .bool(standaloneConflict),
        ]
        if let state = appState {
            fields["phase"] = .string(state.primaryTitle)
            switch action {
            case "open": togglePanel(state: state)
            case "settings": state.openConfig()
            default: break
            }
        }
        return .object(fields)
    }

    // MARK: - 面板窗口（NSPanel 非激活承载 PanelView，阶段三）

    /// 切换面板：已开→关，未开→在屏幕右上（菜单栏下方）打开。
    private func togglePanel(state: AppState) {
        if let panel, panel.isVisible {
            panel.orderOut(nil)
            return
        }
        let panel = panel ?? makePanel(state: state)
        self.panel = panel
        positionPanel(panel)
        panel.makeKeyAndOrderFront(nil)
    }

    private func makePanel(state: AppState) -> NSPanel {
        let hostingView = NSHostingView(rootView: PanelView(app: state))
        hostingView.frame = NSRect(x: 0, y: 0, width: 348, height: 640)
        let panel = NSPanel(
            contentRect: hostingView.frame,
            styleMask: [.nonactivatingPanel, .titled],
            backing: .buffered,
            defer: false)
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = false
        panel.contentView = hostingView
        // 失去焦点自动收起（菜单式体验）：面板激活时监听 didResignKey。
        NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak panel] _ in
            panel?.orderOut(nil)
        }
        return panel
    }

    private func positionPanel(_ panel: NSPanel) {
        guard let screen = NSScreen.main else { return }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: visible.maxX - size.width - 8,
                                     y: visible.maxY - size.height - 6))
    }

    private func closePanel() {
        panel?.orderOut(nil)
        panel = nil
    }

    /// 独立 App 是否在运行（bundle id 口径与独立版 packaging 一致）。
    private static func standaloneAppRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.folo.voice-input").isEmpty
    }

    /// 首次激活把独立 App 时代的配置复制到插件数据目录（保留旧文件、已存在不覆盖，
    /// 与宿主内置插件的 migrateLegacyData 同口径）。重复激活不重复迁移。
    private static func migrateLegacyConfigIfNeeded() {
        let fm = FileManager.default
        let target = Log.configFile
        guard !fm.fileExists(atPath: target.path) else { return }
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let legacy = base.appendingPathComponent("AIVoice/voice-config.json")
        guard legacy != target, fm.fileExists(atPath: legacy.path) else { return }
        try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.copyItem(at: legacy, to: target)
        Log.line("[migrate] 旧配置已复制到插件目录：\(target.path)（旧文件保留）")
    }
}

private struct VoiceInputCommand: CommandHandler {
    let action: @MainActor @Sendable (JSONValue) throws -> JSONValue
    init(_ action: @escaping @MainActor @Sendable (JSONValue) throws -> JSONValue) {
        self.action = action
    }
    func execute(_ input: JSONValue, context: any OperationContext) async throws -> JSONValue {
        try context.checkCancellation()
        return try await action(input)
    }
}

