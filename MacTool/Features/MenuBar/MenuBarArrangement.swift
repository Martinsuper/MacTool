import AppKit
import SwiftUI

extension GlobalHotkeys.Name {
    static let toggleMenuBarIcons = Self("toggleMenuBarIcons")
}

@MainActor
final class MenuBarController: NSObject, Feature {
    let id: FeatureID = .menuBar
    let title = String(localized: "菜单栏整理")

    var isEnabled: Bool {
        get { FeatureFlags.isEnabled(id) }
        set { FeatureFlags.setEnabled(id, newValue) }
    }

    private let bar = NSStatusBar.system
    private let preferences = UserDefaults.standard
    private var toggleItem: NSStatusItem?
    private var divider: NSStatusItem?
    private var extraDivider: NSStatusItem?
    private var hoverMonitor: Any?
    private var activationObserver: NSObjectProtocol?
    private var hideTask: Task<Void, Never>?
    private var collapsed = false
    private var pointerAtMenuBar = false
    private var hotkeyRegistered = false

    func boot() {
        preferences.register(defaults: [
            "hideAfterDelay": 10.0, "smartRevealEnabled": true, "fontSize": 10, "buttonPadding": 25.0
        ])
        if AppRuntime.shouldRunAppStartupSideEffects && isEnabled { start() }
    }

    func start() {
        guard toggleItem == nil else { return }
        toggleItem = makeItem(name: "MacTool.MenuBar.Toggle", action: #selector(toggle))
        divider = makeItem(name: "MacTool.MenuBar.Divider", action: #selector(toggle))
        if !hotkeyRegistered {
            GlobalHotkeys.shared.onKeyDown(for: .toggleMenuBarIcons) { [weak self] in self?.toggle() }
            hotkeyRegistered = true
        }
        GlobalHotkeys.shared.enable(.toggleMenuBarIcons)
        collapsed = preferences.bool(forKey: "hideAtLaunchEnabled")
        updatePreferences()
    }

    func stop() {
        hideTask?.cancel()
        hideTask = nil
        removeRevealObservers()
        for item in [extraDivider, divider, toggleItem].compactMap({ $0 }) {
            bar.removeStatusItem(item)
        }
        extraDivider = nil
        divider = nil
        toggleItem = nil
        GlobalHotkeys.shared.disable(.toggleMenuBarIcons)
    }

    func applicationWillTerminate() { stop() }

    func openSettings() { UnifiedSettings.shared.showPane(.menuBarGeneral) }

    func menuActions() -> [NSMenuItem] {
        let text = collapsed ? String(localized: "展开菜单栏图标") : String(localized: "收起菜单栏图标")
        let item = NSMenuItem(title: text, action: #selector(toggle), keyEquivalent: "")
        item.target = self
        return [item]
    }

    func updatePreferences() {
        guard toggleItem != nil else { return }
        let shouldShowExtra = preferences.bool(forKey: "removeStatusIconEnabled")
        if shouldShowExtra && extraDivider == nil {
            extraDivider = makeItem(name: "MacTool.MenuBar.ExtraDivider", action: #selector(toggle))
        } else if !shouldShowExtra, let extraDivider {
            bar.removeStatusItem(extraDivider)
            self.extraDivider = nil
        }
        if preferences.bool(forKey: "smartRevealEnabled") {
            installRevealObservers()
        } else {
            removeRevealObservers()
        }
        render()
        scheduleHide()
    }

    @objc private func toggle() {
        setCollapsed(!collapsed)
    }

    private func setCollapsed(_ value: Bool) {
        guard toggleItem != nil else { return }
        collapsed = value
        render()
        scheduleHide()
    }

    private func makeItem(name: String, action: Selector) -> NSStatusItem {
        let item = bar.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = name
        item.button?.target = self
        item.button?.action = action
        return item
    }

    private func render() {
        let width = min(45, max(15, preferences.double(forKey: "buttonPadding")))
        let pointSize = min(16, max(6, preferences.double(forKey: "fontSize")))
        let availableWidth = NSScreen.screens.map(\.frame.width).max() ?? 1600
        let expandedSpace = availableWidth + 200

        // The status bar places items to the left of a wider item out of view.
        divider?.length = collapsed ? expandedSpace : width
        divider?.button?.image = collapsed ? nil : symbol("line.vertical", size: pointSize)
        divider?.button?.toolTip = String(localized: "按住 Command 拖动分隔线，将想收起的图标放到左侧")
        extraDivider?.length = width
        extraDivider?.button?.image = collapsed ? nil : symbol("line.vertical.line.vertical", size: pointSize)
        extraDivider?.button?.toolTip = String(localized: "额外分隔线")
        toggleItem?.length = width
        toggleItem?.button?.image = symbol(collapsed ? "chevron.left" : "chevron.right", size: pointSize)
        toggleItem?.button?.toolTip = collapsed ? String(localized: "展开菜单栏图标") : String(localized: "收起菜单栏图标")
        toggleItem?.isVisible = !collapsed || !preferences.bool(forKey: "noIconMode")
    }

    private func symbol(_ name: String, size: Double) -> NSImage? {
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
        image?.isTemplate = true
        return image
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = nil
        guard !collapsed, preferences.bool(forKey: "hideAfterDelayEnabled") else { return }
        let delay = min(120, max(1, preferences.double(forKey: "hideAfterDelay")))
        hideTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self else { return }
            if self.pointerAtMenuBar {
                self.scheduleHide()
            } else {
                self.setCollapsed(true)
            }
        }
    }

    private func installRevealObservers() {
        guard activationObserver == nil else { return }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.collapsed else { return }
                self.setCollapsed(false)
            }
        }
        hoverMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            self?.updatePointerLocation()
        }
    }

    private func updatePointerLocation() {
        let cursor = NSEvent.mouseLocation
        let inMenuBar = NSScreen.screens.contains { screen in
            let frame = screen.frame
            return frame.contains(cursor) && cursor.y >= frame.maxY - bar.thickness
        }
        let entered = inMenuBar && !pointerAtMenuBar
        pointerAtMenuBar = inMenuBar
        if entered && collapsed { setCollapsed(false) }
    }

    private func removeRevealObservers() {
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        if let hoverMonitor { NSEvent.removeMonitor(hoverMonitor) }
        activationObserver = nil
        hoverMonitor = nil
        pointerAtMenuBar = false
    }
}

struct MenuBarSettingsView: View {
    let controller: MenuBarController

    @AppStorage("hideAtLaunchEnabled") private var atLaunch = false
    @AppStorage("hideAfterDelayEnabled") private var autoHide = false
    @AppStorage("hideAfterDelay") private var delay = 10.0
    @AppStorage("smartRevealEnabled") private var smartReveal = true
    @AppStorage("noIconMode") private var hideToggle = false
    @AppStorage("removeStatusIconEnabled") private var extraDivider = false
    @AppStorage("fontSize") private var fontSize = 10
    @AppStorage("buttonPadding") private var buttonPadding = 25.0

    var body: some View {
        MTSettingsSection("图标位置", footer: "按住 Command 拖动图标。将需要收起的图标移到分隔线左侧。") {
            Toggle("启动时收起图标", isOn: $atLaunch)
            Toggle("显示额外分隔线", isOn: $extraDivider).onChange(of: extraDivider) { controller.updatePreferences() }
            Toggle("收起时隐藏切换图标", isOn: $hideToggle).onChange(of: hideToggle) { controller.updatePreferences() }
            Stepper("图标大小 \(fontSize)", value: $fontSize, in: 6...16)
                .onChange(of: fontSize) { controller.updatePreferences() }
            Stepper("分隔线间距 \(Int(buttonPadding))", value: $buttonPadding, in: 15...45, step: 5)
                .onChange(of: buttonPadding) { controller.updatePreferences() }
        }
        MTSettingsSection("显示与收起") {
            HotkeyRecorder(name: .toggleMenuBarIcons)
            Toggle("切换应用或移入菜单栏时展开", isOn: $smartReveal)
                .onChange(of: smartReveal) { controller.updatePreferences() }
            Toggle("延时后自动收起", isOn: $autoHide)
                .onChange(of: autoHide) { controller.updatePreferences() }
            Stepper("等待 \(Int(delay)) 秒", value: $delay, in: 1...120)
                .disabled(!autoHide)
                .onChange(of: delay) { controller.updatePreferences() }
        }
    }
}
