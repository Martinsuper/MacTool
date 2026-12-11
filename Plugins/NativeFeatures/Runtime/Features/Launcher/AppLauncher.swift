#if MACTOOL_FEATURE_LAUNCHER || MACTOOL_UI_TEST_HOST
import AppKit
import NativeFeatureContracts
import Observation
import PluginSDK

struct LaunchTarget: Identifiable, Codable, Equatable {
    let location: URL
    let name: String

    var id: URL { location }
    var hotkey: GlobalHotkeys.Name { .init("launcher.\(location.absoluteString)") }

    private enum CodingKeys: String, CodingKey {
        case location = "appBundleURL"
        case name = "appDisplayName"
    }
}

@MainActor
@Observable
final class LauncherController: NSObject, Feature {
    let id: FeatureID = .launcher
    let title = String(localized: "应用启动器")

    var isEnabled: Bool {
        get { FeatureFlags.isEnabled(id) }
        set { FeatureFlags.setEnabled(id, newValue) }
    }

    static let modifiers: [(label: String, flag: NSEvent.ModifierFlags, keys: Set<UInt16>)] = [
        ("Control", .control, [59, 62]), ("Option", .option, [58, 61]),
        ("Command", .command, [54, 55]), ("Shift", .shift, [56, 60])
    ]

    private let preferences = UserDefaults.standard
    /// 标量设置同步层（启用快捷键/暂停修饰键/恢复延时，见 SettingsMirrorSync）。
    var settingsSync: SettingsMirrorSync?
    private let file = NativeFeatureStorage.directory(for: .launcher).appendingPathComponent("apps.json")
    private(set) var targets: [LaunchTarget] = []
    private(set) var readError: String?
    var operationError: String?
    /// 宿主管理状态读面：双击修饰键暂停窗口内为 true。
    var shortcutsPaused: Bool { resumeTask != nil }
    private var active = false
    private var registered: Set<URL> = []
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var modifierPressedAt: TimeInterval?
    private var previousTap: TimeInterval?
    private var resumeTask: Task<Void, Never>?

    func boot() {
        if AppRuntime.shouldRunAppStartupSideEffects {
            preferences.register(defaults: ["EnableShortcut": true, "DelayInterval": 1.0])
            if FileManager.default.fileExists(atPath: file.path) {
                do {
                    let decoded = try JSONDecoder().decode([LaunchTarget].self, from: Data(contentsOf: file))
                    var seen = Set<URL>()
                    targets = decoded.filter { $0.location.isFileURL && seen.insert($0.location).inserted }
                } catch {
                    readError = String(localized: "无法读取应用列表。现有配置文件已保留。")
                }
            }

        } else {
            // Tests use the settings UI with an empty launcher list.
            preferences.register(defaults: ["EnableShortcut": true, "DelayInterval": 1.0])
        }
    }

    func start() {
        guard !active else { return }
        active = true
        refreshShortcuts()
    }

    /// 注入宿主设置存储并启动同步（激活时由 NativeFeatureInstance 调用）：
    /// 应用列表与逐应用快捷键经 manage 命令进宿主，本同步只覆盖声明标量字段。
    func attachSettings(_ access: any SettingsAccess) async {
        typealias Field = SettingsMirrorSync.Field
        let preferences = self.preferences
        guard let sync = try? SettingsMirrorSync(
            access: access,
            routeRaw: NativeFeatureCatalog.launcherSettingsRouteRaw,
            fields: [
                SettingsMirrorSync.defaultsField(shortKey: "enableShortcut", defaultsKey: "EnableShortcut", kind: .bool, defaults: preferences),
                SettingsMirrorSync.defaultsField(shortKey: "enableDeactivateKey", defaultsKey: "EnableDeactivateKey", kind: .bool, defaults: preferences),
                SettingsMirrorSync.defaultsField(shortKey: "deactivateKey", defaultsKey: "DeactivateKey", kind: .integer, defaults: preferences),
                SettingsMirrorSync.defaultsField(shortKey: "delayInterval", defaultsKey: "DelayInterval", kind: .number, defaults: preferences)
            ],
            pollInterval: 5,
            onApply: { [weak self] in
                self?.refreshShortcuts()
                self?.updateDeactivateMonitor()
            }
        ) else { return }
        settingsSync?.stop()
        settingsSync = sync
        await sync.start()
    }

    func stop() {
        settingsSync?.stop()
        settingsSync = nil
        active = false
        resumeTask?.cancel()
        resumeTask = nil
        updateDeactivateMonitor()
        refreshShortcuts()
    }

    func updateDeactivateMonitor() {
        let shouldMonitor = active &&
            preferences.bool(forKey: "EnableShortcut") &&
            preferences.bool(forKey: "EnableDeactivateKey")
        if shouldMonitor {
            guard globalMonitor == nil && localMonitor == nil else { return }
            let events: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown]
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] event in
                self?.handleModifier(event)
            }
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
                self?.handleModifier(event)
                return event
            }
        } else {
            for token in [globalMonitor, localMonitor].compactMap({ $0 }) {
                NSEvent.removeMonitor(token)
            }
            globalMonitor = nil
            localMonitor = nil
            modifierPressedAt = nil
            previousTap = nil
        }
    }

    func applicationWillTerminate() { stop() }

    /// “管理应用…”改指宿主统一页：启动器不再有插件内独立设置页（清单不声明 .settings），
    /// 生产进程经宿主激活通知请求打开设置页启动器 tab（通知名与 userInfo 键同宿主
    /// HostSingleInstanceGuard/应用委托口径）。测试 harness 是单体宿主、无宿主进程，
    /// 仍用插件内窗口以便 UI 测试覆盖同一入口。
    @objc func openSettings() {
        if Bundle.main.object(forInfoDictionaryKey: "MacToolFeatureID") as? String == "test-harness" {
            UnifiedSettings.shared.showPane(.launcher)
            return
        }
        DistributedNotificationCenter.default().post(
            name: Notification.Name("com.mactool.MacTool.activateExistingInstance"),
            object: nil,
            userInfo: [
                "mactoolHostAction": "settings",
                "mactoolHostPluginID": "com.mactool.feature.launcher",
            ])
    }

    func menuActions() -> [NSMenuItem] {
        let submenu = NSMenu()
        if targets.isEmpty {
            let placeholder = NSMenuItem(title: String(localized: "尚未添加应用"), action: nil, keyEquivalent: "")
            placeholder.isEnabled = false
            submenu.addItem(placeholder)
        }
        for target in targets {
            let item = NSMenuItem(title: target.name, action: #selector(openMenuTarget(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = target.location
            item.image = NSWorkspace.shared.icon(forFile: target.location.path)
            item.image?.size = NSSize(width: 16, height: 16)
            item.showShortcut(for: target.hotkey)
            submenu.addItem(item)
        }
        submenu.addItem(.separator())
        let manage = NSMenuItem(title: String(localized: "管理应用…"), action: #selector(openSettings), keyEquivalent: "")
        manage.target = self
        submenu.addItem(manage)
        let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        entry.submenu = submenu
        return [entry]
    }

    func add(_ urls: [URL]) {
        var updated = targets
        for url in urls {
            let location = url.standardizedFileURL
            guard let bundle = Bundle(url: location), bundle.bundleIdentifier != nil,
                  !updated.contains(where: { $0.location.standardizedFileURL == location }) else { continue }
            let fallback = location.deletingPathExtension().lastPathComponent
            let display = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
            updated.append(LaunchTarget(location: location, name: display ?? name ?? fallback))
        }
        if updated != targets { update(updated) }
    }

    func remove(_ entry: LaunchTarget) {
        guard update(targets.filter { $0.id != entry.id }) else { return }
        GlobalHotkeys.shared.disable(entry.hotkey)
        GlobalHotkeys.shared.setShortcut(nil, for: entry.hotkey)
    }

    func move(_ entry: LaunchTarget, by offset: Int) {
        guard let index = targets.firstIndex(of: entry), targets.indices.contains(index + offset) else { return }
        var updated = targets
        updated.swapAt(index, index + offset)
        update(updated)
    }

    func refreshShortcuts() {
        updateDeactivateMonitor()
        for entry in targets {
            if active, registered.insert(entry.location).inserted {
                GlobalHotkeys.shared.onKeyDown(for: entry.hotkey) { [weak self] in
                    guard let self, self.active, self.resumeTask == nil,
                          self.targets.contains(where: { $0.id == entry.id }) else { return }
                    self.open(entry.location)
                }
            }
            if active && resumeTask == nil && preferences.bool(forKey: "EnableShortcut") {
                GlobalHotkeys.shared.enable(entry.hotkey)
            } else {
                GlobalHotkeys.shared.disable(entry.hotkey)
            }
        }
    }

    @discardableResult
    private func update(_ updated: [LaunchTarget]) -> Bool {
        guard readError == nil else { return false }
        do {
            if AppRuntime.shouldRunAppStartupSideEffects {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(updated).write(to: file, options: .atomic)
            }
            targets = updated
            refreshShortcuts()
            return true
        } catch {
            operationError = String(localized: "无法保存应用列表。请检查 MacTool 数据目录的访问权限。")
            return false
        }
    }

    @objc private func openMenuTarget(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { open(url) }
    }

    private func open(_ url: URL) {
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.bundleURL?.standardizedFileURL == url.standardizedFileURL {
            frontmost.hide()
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: .init()) { [weak self] _, error in
            guard error != nil else { return }
            Task { @MainActor in self?.presentOpenError(for: url) }
        }
    }

    private func presentOpenError(for url: URL) {
        let name = url.deletingPathExtension().lastPathComponent
        AppNoticeCenter.shared.show(
            String(localized: "无法打开 \(name)：请确认应用仍在原位置，或在设置页重新添加。"),
            kind: .error
        )
    }

    private func handleModifier(_ event: NSEvent) {
        let index = preferences.integer(forKey: "DeactivateKey")
        guard active, preferences.bool(forKey: "EnableDeactivateKey"), Self.modifiers.indices.contains(index) else { return }
        let modifier = Self.modifiers[index]
        let relevantFlags: NSEvent.ModifierFlags = [.command, .option, .shift, .control]

        guard event.type == .flagsChanged, modifier.keys.contains(event.keyCode) else {
            modifierPressedAt = nil
            previousTap = nil
            return
        }
        let flags = event.modifierFlags.intersection(relevantFlags)
        if flags == modifier.flag {
            modifierPressedAt = event.timestamp
        } else if flags.isEmpty, let pressedAt = modifierPressedAt {
            modifierPressedAt = nil
            guard event.timestamp - pressedAt <= 0.3 else {
                previousTap = nil
                return
            }
            if let previousTap, event.timestamp - previousTap <= 0.35 {
                self.previousTap = nil
                pauseShortcuts()
            } else {
                previousTap = event.timestamp
            }
        } else {
            modifierPressedAt = nil
            previousTap = nil
        }
    }

    private func pauseShortcuts() {
        resumeTask?.cancel()
        let delay = min(2, max(0.1, preferences.double(forKey: "DelayInterval")))
        resumeTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.resumeTask = nil
            self?.refreshShortcuts()
        }
        refreshShortcuts()
    }
}

#endif
