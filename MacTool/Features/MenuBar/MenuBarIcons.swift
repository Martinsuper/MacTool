import Cocoa
import Defaults
import Settings

struct MenuBarAccessibilityItem: Identifiable {
    let id: String
    let name: String
    let position: NSPoint
    let role: String
    let writableAttributes: [String]
}

enum MenuBarAccessibilityInspector {
    private static let candidateAttributes = ["AXHidden", "AXPosition", "AXSize"]

    static func scan() throws -> [MenuBarAccessibilityItem] {
        guard AXIsProcessTrusted() else {
            throw ScanError.accessibilityPermissionRequired
        }
        guard let systemUIServer = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == "com.apple.systemuiserver"
        }) else {
            throw ScanError.systemUIServerUnavailable
        }

        let root = AXUIElementCreateApplication(systemUIServer.processIdentifier)
        var items: [MenuBarAccessibilityItem] = []
        collectItems(from: root, depth: 0, items: &items)
        return items.sorted { $0.position.x > $1.position.x }
    }

    private static func collectItems(
        from element: AXUIElement,
        depth: Int,
        items: inout [MenuBarAccessibilityItem]
    ) {
        guard depth < 8 else { return }

        let role = attributeString(kAXRoleAttribute as String, from: element) ?? ""
        let children = attributeElements(kAXChildrenAttribute as String, from: element)
        if children.isEmpty, let position = attributePoint(kAXPositionAttribute as String, from: element) {
            let name = attributeString(kAXTitleAttribute as String, from: element)
                ?? attributeString(kAXDescriptionAttribute as String, from: element)
                ?? attributeString(kAXValueAttribute as String, from: element)
                ?? role
            let writableAttributes = candidateAttributes.filter {
                isAttributeSettable($0, on: element)
            }
            items.append(MenuBarAccessibilityItem(
                id: "\(role)-\(name)-\(Int(position.x))-\(Int(position.y))",
                name: name,
                position: position,
                role: role,
                writableAttributes: writableAttributes
            ))
            return
        }

        for child in children {
            collectItems(from: child, depth: depth + 1, items: &items)
        }
    }

    private static func isAttributeSettable(_ attribute: String, on element: AXUIElement) -> Bool {
        var isSettable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(element, attribute as CFString, &isSettable) == .success
            && isSettable.boolValue
    }

    private static func attributeString(_ attribute: String, from element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func attributePoint(_ attribute: String, from element: AXUIElement) -> NSPoint? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value,
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(value as! AXValue, .cgPoint, &point) else { return nil }
        return point
    }

    private static func attributeElements(_ attribute: String, from element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let children = value as? [AXUIElement] else { return [] }
        return children
    }

    enum ScanError: LocalizedError {
        case accessibilityPermissionRequired
        case systemUIServerUnavailable

        var errorDescription: String? {
            switch self {
            case .accessibilityPermissionRequired:
                return "请先授予辅助功能权限。"
            case .systemUIServerUnavailable:
                return "无法访问系统菜单栏服务。"
            }
        }
    }
}

public final class MenuBarIcons {
    static var shared = MenuBarIcons()
    private var menuBarIcons: [HelperstatusIcon] = []
    private var timerToCheckUserInteraction = Timer()
    private var timerToHideMenuBarIcons = Timer()
    private var previousApp = NSRunningApplication()
    private var applicationActivationObserver: NSObjectProtocol?
    private var mouseMoveMonitor: Any?
    private var isMouseInMenuBar = false
    private var isSmartRevealMonitoringActive = false

    private init() {
        menuBarIcons.append(NormalStatusIcon())

        if !hideBothMenuBarIcons  || !Defaults[.isShortcutSet] {
            menuBarIcons.append(NormalStatusIcon())
        }

        if enableRemoveIcon {
            menuBarIcons.append(RemoveStatusIcon())
        }

        if hideStatusBarIconsAfterDelay {
            startTimer()
        }

        Defaults.observe(.isShortcutSet) { change in
            self.triggerHideBothMenuBarIcons()
        }
        .tieToLifetime(of: self)
    }

    private func startUserInteractionTimer() {
        guard Defaults[.hideAfterDelayEnabled] else {
            stopUserInteractionTimer()
            return
        }
        // Invalidate any existing timer before scheduling a new one; otherwise
        // repeated calls (show/showAll/observe/didSet) stack multiple 0.5s
        // polling timers that never stop and keep taking full-window snapshots.
        stopUserInteractionTimer()
        timerToCheckUserInteraction = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            if self.isUserInteractingWithStatusBar() {
                self.resetTimer()
            }
        }
        // 交互检测对触发时刻不敏感, 给 0.1s 容差让系统合并唤醒, 降低图标显示期间
        // 每 0.5s 一次 CGWindowListCopyWindowInfo 全窗口枚举带来的后台能耗。
        timerToCheckUserInteraction.tolerance = 0.1
    }

    private func stopUserInteractionTimer() {
        timerToCheckUserInteraction.invalidate()
    }

    // MARK: Observe changes to settings
    public var hideStatusBarIconsAtLaunch: Bool = Defaults[.hideAtLaunchEnabled] {
        didSet {
            Defaults[.hideAtLaunchEnabled] = self.hideStatusBarIconsAtLaunch
        }
    }

    public var hideStatusBarIconsAfterDelay: Bool = Defaults[.hideAfterDelayEnabled] {
        didSet {
            Defaults[.hideAfterDelayEnabled] = self.hideStatusBarIconsAfterDelay
            if hideStatusBarIconsAfterDelay {
                startTimer()
            } else {
                stopTimer()
            }
        }
    }

    public var hideBothMenuBarIcons: Bool = Defaults[.noIconMode] {
        didSet {
            Defaults[.noIconMode] = self.hideBothMenuBarIcons
            triggerHideBothMenuBarIcons()
        }
    }

    public var smartRevealEnabled: Bool = Defaults[.smartRevealEnabled] {
        didSet {
            Defaults[.smartRevealEnabled] = smartRevealEnabled
            updateSmartRevealMonitoring()
        }
    }

    public func triggerHideBothMenuBarIcons() {
        let normalStatusIconsCount = menuBarIcons.filter { $0.type == .normal}.count
        if hideBothMenuBarIcons && Defaults[.isShortcutSet] {
            if normalStatusIconsCount == 2 {
                let rightMenuBarIconKindXPos = get(menuBarIcon: .normalRight).xPositionOnScreen
                menuBarIcons.removeAll { $0.xPositionOnScreen == rightMenuBarIconKindXPos }
            }
        } else if !hideBothMenuBarIcons && Defaults[.isShortcutSet] || !Defaults[.isShortcutSet] {
            if normalStatusIconsCount == 1 {
                show()
                menuBarIcons.append(NormalStatusIcon())
            }
        }
        show()
    }

    public var enableRemoveIcon: Bool = Defaults[.removeIconEnabled] {
        didSet {
            Defaults[.removeIconEnabled] = self.enableRemoveIcon
            if enableRemoveIcon {
                menuBarIcons.append(RemoveStatusIcon())
            } else {
                menuBarIcons.removeAll { $0.type == .remove }
            }
            showAll()
        }
    }

    public var enableIconAndMenu: Bool = Defaults[.showIconAndMenuEnabled] {
        didSet {
            Defaults[.showIconAndMenuEnabled] = self.enableIconAndMenu
            if self.enableIconAndMenu == false {
                MainActor.assumeIsolated {
                    UnifiedSettings.shared.show(.menuBarGeneral)
                }
            }
        }
    }

    public var iconFontSize: Int = Defaults[.iconSize] {
        didSet {
            Defaults[.iconSize] = self.iconFontSize
            for icon in menuBarIcons {
                icon.setSize()
            }
        }
    }

    public var buttonPadding: CGFloat = Defaults[.buttonPadding] {
        didSet {
            Defaults[.buttonPadding] = self.buttonPadding
            for icon in menuBarIcons {
                icon.setSize()
            }
        }
    }

    // MARK: Public methods
    public func hide() {
        perform(action: .hide, statusIcon: .remove)
        perform(action: .hide, statusIcon: .normalLeft)
        if Defaults[.noIconMode] && Defaults[.isShortcutSet] {
            perform(action: .hide, statusIcon: .normalRight)
        }
        didHideStatusBarIcons()
        hideIconAndMenu()
    }

    public func hideAtLaunch() {
        if hideStatusBarIconsAtLaunch {
            if #available(macOS 11.0, *) {
                Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { _ in
                   self.hide()
                }
            } else {
                self.hide()
            }
        }
    }

    public func show() {
        resetTimer()
        perform(action: .hide, statusIcon: .remove)
        perform(action: .show, statusIcon: .normalLeft)
        if Defaults[.noIconMode] {
            perform(action: .show, statusIcon: .normalRight)
        }
        didShowStatusBarIcons()
        showIconAndMenu()
    }

    public func toggle() {
        if get(menuBarIcon: .normalLeft).isShown {
            hide()
        } else {
            show()
        }
    }

    public func toggleRemove() {
        if get(menuBarIcon: .remove).isShown {
            perform(action: .hide, statusIcon: .remove)
        } else {
            perform(action: .show, statusIcon: .remove)
        }
    }

    public func showIconAndMenu() {
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier != AppInfo.bundleIdentifier {
            previousApp = NSWorkspace.shared.frontmostApplication!
        }
        if Defaults[.showIconAndMenuEnabled] {
            _ = MenuBarIcons.toggleDockIcon(showIcon: true)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    public func hideIconAndMenu() {
        if Defaults[.showIconAndMenuEnabled] {
            _ = MenuBarIcons.toggleDockIcon(showIcon: false)
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == AppInfo.bundleIdentifier {
                previousApp.activate()
            }
        }
    }

    /// Force show all menu-bar icons
    public func showAll(restartAutoHide: Bool = true) {
        perform(action: .show, statusIcon: .remove)
        perform(action: .show, statusIcon: .normalLeft)
        perform(action: .show, statusIcon: .normalRight)
        if restartAutoHide {
            didShowStatusBarIcons()
        } else {
            stopTimer()
            stopUserInteractionTimer()
        }
    }

    public func startSmartRevealMonitoring() {
        isSmartRevealMonitoringActive = true
        updateSmartRevealMonitoring()
    }

    public func stopSmartRevealMonitoring() {
        isSmartRevealMonitoringActive = false
        removeSmartRevealMonitoring()
    }

    private func removeSmartRevealMonitoring() {
        if let applicationActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(applicationActivationObserver)
            self.applicationActivationObserver = nil
        }
        if let mouseMoveMonitor {
            NSEvent.removeMonitor(mouseMoveMonitor)
            self.mouseMoveMonitor = nil
        }
        isMouseInMenuBar = false
    }

    public func handleOptionClick() {
        showIconAndMenu()
        if get(menuBarIcon: .normalLeft).isShown {
            MenuBarIcons.shared.perform(
                action: .toggle,
                statusIcon: .remove
            )
        } else {
            MenuBarIcons.shared.perform(
                action: .show,
                statusIcon: .normalLeft
            )
            MenuBarIcons.shared.perform(
                action: .show,
                statusIcon: .remove
            )
        }
        stopUserInteractionTimer()
        startUserInteractionTimer()
        resetTimer()
    }

    // MARK: Show/hide lifecycle
    private func didShowStatusBarIcons() {
        //startTimer()
        startUserInteractionTimer()
    }

    private func updateSmartRevealMonitoring() {
        guard isSmartRevealMonitoringActive && smartRevealEnabled else {
            removeSmartRevealMonitoring()
            return
        }

        if applicationActivationObserver == nil {
            applicationActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      application.bundleIdentifier != AppInfo.bundleIdentifier else { return }
                self?.revealIfHidden()
            }
        }

        if mouseMoveMonitor == nil {
            mouseMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
                self?.handleMouseMoved(to: event.locationInWindow)
            }
        }
    }

    private func handleMouseMoved(to point: NSPoint) {
        let isInMenuBar = NSScreen.screens.contains { screen in
            let menuBarHeight = min(28, screen.frame.height)
            return NSRect(
                x: screen.frame.minX,
                y: screen.frame.maxY - menuBarHeight,
                width: screen.frame.width,
                height: menuBarHeight
            ).contains(point)
        }

        if isInMenuBar && !isMouseInMenuBar {
            revealIfHidden()
        }
        isMouseInMenuBar = isInMenuBar
    }

    private func revealIfHidden() {
        guard get(menuBarIcon: .normalLeft).isHidden else { return }
        show()
    }

    private func didHideStatusBarIcons() {
        stopTimer()
        stopUserInteractionTimer()
    }

    private func willHideStatusBarIcons() {
        guard Defaults[.hideAfterDelayEnabled] else {
            return
        }

        // don't hide on user interaction with menu bar
        guard !isUserInteractingWithStatusBar() else {
            resetTimer()
            return
        }

        MenuBarIcons.shared.hide()
    }

    // MARK: timerToHideMenuBarIcons methods
    private func startTimer() {
        guard Defaults[.hideAfterDelayEnabled] else {
            stopTimer()
            return
        }
        timerToHideMenuBarIcons = Timer.scheduledTimer(withTimeInterval: Defaults[.hideAfterDelay], repeats: false) { (_: Timer) -> Void in
            self.willHideStatusBarIcons()
        }
    }

    private func stopTimer() {
        timerToHideMenuBarIcons.invalidate()
    }

    func resetTimer() {
        self.stopTimer()
        self.startTimer()
    }

    // MARK: Private methods
    /// Will fail silently if statusIcon does not exist
    private func perform(action: StatusIconAction, statusIcon: MenuBarIconKind) {
        if statusIcon == .remove {
            guard Defaults[.removeIconEnabled] else {
                return
            }
        }
        let theStatusIcon: HelperstatusIcon = get(menuBarIcon: statusIcon)
        switch action {
        case .show:
            theStatusIcon.show()
        case .hide:
            theStatusIcon.hide()
        case .toggle:
            theStatusIcon.toggle()
        }
    }

    /// Will crash if trying to get ´MenuBarIconKind´ which does not exist in the menu bar
    private func get(menuBarIcon: MenuBarIconKind) -> HelperstatusIcon {
        var normalStatusIconsXPosition: [CGFloat] = []
        for statusIcon in menuBarIcons where statusIcon.type == .normal {
            normalStatusIconsXPosition.append(statusIcon.xPositionOnScreen)
        }
        switch menuBarIcon {
        case .remove:
            guard let removeStatusIcon = menuBarIcons.first(where: { $0.type == .remove }) else {
                fatalError("Failed getting remove status icon")
            }
            return removeStatusIcon
        case .normalLeft:
            guard let leftStatusIcon = menuBarIcons.first(where: { $0.xPositionOnScreen == normalStatusIconsXPosition.min() }) else {
                fatalError("Failed getting status icon on the left")
            }
            return leftStatusIcon
        case .normalRight:
            guard let rightStatusIcon = menuBarIcons.first(where: { $0.xPositionOnScreen == normalStatusIconsXPosition.max() }) else {
                fatalError("Failed getting status icon on the right")
            }
            return rightStatusIcon
        }
    }

    /// hide and show dock icon and thus its menu bar: to free up space to show more menu bar icons
    public class func toggleDockIcon(showIcon state: Bool) -> Bool {
        if state {
            return NSApp.setActivationPolicy(NSApplication.ActivationPolicy.regular)
        } else {
            return NSApp.setActivationPolicy(NSApplication.ActivationPolicy.accessory)
        }
    }

    /// Determines if the user is interacting with the menu bar based on level, owner and y-coordinate
    ///
    /// - Returns: Returns whether the user is interacting with the menu bar or not
    private func isUserInteractingWithStatusBar() -> Bool {
        let windowListType = CGWindowListOption.optionOnScreenOnly
        guard let windowInfoList = CGWindowListCopyWindowInfo(windowListType, kCGNullWindowID) as NSArray? as? [[String: AnyObject]] else {
            return false
        }

        // 单趟遍历: 每个窗口只建一次 Window, 按 owner 归类状态栏图标的 y 坐标,
        // 其余窗口暂存。替代原来两趟 O(n²) 嵌套 + 每个窗口重复建 Window 的写法,
        // 判定结果完全一致(检测"某状态栏应用是否弹出了紧贴其图标下方的菜单")。
        var statusIconYsByOwner: [String: [Int]] = [:]
        var otherWindows: [Window] = []

        for windowInfo in windowInfoList {
            guard let window = Window(windowInfo),
                // If the preferences window are close to the menu bar it won't auto hide
                window.owner != "MacTool" else {
                    continue
            }

            if window.isStatusIcon {
                statusIconYsByOwner[window.owner, default: []].append(window.y)
            } else {
                otherWindows.append(window)
            }
        }

        if statusIconYsByOwner.isEmpty {
            return false
        }

        for window in otherWindows {
            guard let statusYs = statusIconYsByOwner[window.owner] else { continue }
            for statusY in statusYs where (statusY + 22...statusY + 30).contains(window.y) {
                return true
            }
        }

        return false
    }

    /// Wrapper class for CGWindowList
    private class Window {
        var x: Int = 0
        var y: Int = 0
        var width: Int = 0
        var height: Int = 0

        var level: Int
        var owner: String

        init?(_ windowInfo: [String: AnyObject]) {
            guard let level = windowInfo[kCGWindowLayer as String] as? Int else {
                return nil
            }
            guard let owner = windowInfo[kCGWindowOwnerName as String] as? String else {
                return nil
            }

            self.level = level
            self.owner = owner

            let bounds: [String: Int] = windowInfo[kCGWindowBounds as String] as! [String: Int]
            for item in bounds {
                switch item.key {
                case "X":
                    x = item.value
                case "Y":
                    y = item.value
                case "Width":
                    width = item.value
                case "Height":
                    height = item.value
                default:
                    continue
                }
            }
        }

        var isStatusIcon: Bool {
            guard level == 25 && height == 22 else {
                return false
            }
            return true
        }
    }
}
