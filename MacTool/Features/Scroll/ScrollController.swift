//  ScrollController.swift
//  MacTool
//  Booted by MacToolAppDelegate. Preserves the CGEventTap-based scroll/button
//  interception, Logi/HID integration, and accessibility-permission lifecycle.
//  The single-instance guard (preventMultiRunning) is intentionally dropped —
//  MacTool is the single process now.

import Cocoa

final class ScrollController: NSObject, Feature {
    let id: FeatureID = .scroll
    let title = NSLocalizedString("feature_scroll", value: "Smooth Scrolling", comment: "")

    var isEnabled: Bool {
        get { FeatureFlags.isEnabled(.scroll) }
        set { FeatureFlags.setEnabled(.scroll, newValue) }
    }

    // 防抖定时器: 显示器参数变化通知
    private var screenChangeTimer: Timer?
    // 权限恢复轮询定时器
    private var permissionRecoveryTimer: Timer?
    private var screenParametersObserver: NSObjectProtocol?
    private var observingLifecycle = false

    private var booted = false

    func boot() {
        // 必须最早调用: 清理会传染给子进程的调试器注入 env
        ShortcutExecutor.sanitizeOwnLaunchEnvironment()

        guard AppRuntime.shouldRunAppStartupSideEffects else {
            NSLog("Running under XCTest; skipping app startup side effects")
            return
        }

        // 读取用户设置
        Options.shared.readOptions()

        LogiCenter.shared.installBridge(LogiIntegrationBridge.shared)
        ShortcutExecutor.shared.scrollActionPort = ScrollCore.shared
        ShortcutExecutor.shared.modifierFlagsProvider = InputProcessor.shared
        LogiUsageBootstrap.installOptionsObservers()
        LogiUsageBootstrap.refreshAll()

        booted = true

        if isEnabled {
            start()
        }
    }

    func start() {
        guard booted else { return }
        installLifecycleObservers()
        startWithAccessibilityPermissionsChecker(nil)
    }

    func stop() {
        permissionRecoveryTimer?.invalidate()
        permissionRecoveryTimer = nil
        screenChangeTimer?.invalidate()
        screenChangeTimer = nil
        removeLifecycleObservers()
        LogiCenter.shared.stop()
        ScrollCore.shared.disable()
        ButtonCore.shared.disable()
    }

    func openSettings() {
        UnifiedSettings.shared.show(.scrollScrolling)
    }

    func menuActions() -> [NSMenuItem] {
        let item = NSMenuItem(
            title: NSLocalizedString("menu_smooth_scroll", value: "Smooth Scrolling", comment: ""),
            action: #selector(toggleSmoothScrolling),
            keyEquivalent: ""
        )
        item.target = self
        // 与设置页同一数据源;smooth 的 didSet 已自动 markChanged 持久化。
        item.state = Options.shared.scroll.smooth ? .on : .off
        return [item]
    }

    @objc private func toggleSmoothScrolling() {
        Options.shared.scroll.smooth.toggle()
    }

    func applicationWillTerminate() {
        guard AppRuntime.shouldRunAppStartupSideEffects else { return }
        LogiCenter.shared.stop()
        ScrollCore.shared.disable()
        ButtonCore.shared.disable()
        // 写入尚未 flush 的脏配置组
        Options.shared.flushPendingSaves()
    }

    private func installLifecycleObservers() {
        guard !observingLifecycle else { return }
        observingLifecycle = true

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.addObserver(
            self,
            selector: #selector(sessionDidActive),
            name: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil
        )
        workspaceCenter.addObserver(
            self,
            selector: #selector(sessionDidResign),
            name: NSWorkspace.sessionDidResignActiveNotification,
            object: nil
        )
        workspaceCenter.addObserver(
            self,
            selector: #selector(sessionDidResign),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        workspaceCenter.addObserver(
            self,
            selector: #selector(sessionDidActive),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )

        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isEnabled else { return }
                self.screenChangeTimer?.invalidate()
                self.screenChangeTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { _ in
                    ScrollPoster.shared.recreateDisplayLink()
                }
            }
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAccessibilityPermissionLost),
            name: .mtAccessibilityPermissionLost,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleHIDDeviceAccessDenied),
            name: .mtHIDDeviceAccessDenied,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(retryHIDDeviceAccess),
            name: .mtHIDDeviceAccessRetryRequested,
            object: nil
        )
    }

    private func removeLifecycleObservers() {
        guard observingLifecycle else { return }
        observingLifecycle = false
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(
            self,
            name: .mtAccessibilityPermissionLost,
            object: nil
        )
        NotificationCenter.default.removeObserver(
            self,
            name: .mtHIDDeviceAccessDenied,
            object: nil
        )
        NotificationCenter.default.removeObserver(
            self,
            name: .mtHIDDeviceAccessRetryRequested,
            object: nil
        )
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
            self.screenParametersObserver = nil
        }
    }

    // 检查是否有访问 accessibility 权限, 如果有则启动滚动处理, 并结束计时器
    @objc func startWithAccessibilityPermissionsChecker(_ timer: Timer?) {
        guard booted, isEnabled else {
            timer?.invalidate()
            permissionRecoveryTimer?.invalidate()
            permissionRecoveryTimer = nil
            return
        }
        if Utils.isHadAccessibilityPermissions() {
            let scrollStarted = ScrollCore.shared.enable()
            ButtonCore.shared.enable()
            LogiCenter.shared.start()
            if scrollStarted {
                timer?.invalidate()
                permissionRecoveryTimer?.invalidate()
                permissionRecoveryTimer = nil
                return
            }
        }
        if permissionRecoveryTimer == nil {
            permissionRecoveryTimer = Timer.scheduledTimer(
                timeInterval: 5.0,
                target: self,
                selector: #selector(startWithAccessibilityPermissionsChecker(_:)),
                userInfo: nil,
                repeats: true
            )
        }
    }

    // 在切换用户时停止滚动处理
    @objc func sessionDidActive(notification: NSNotification) {
        guard isEnabled else { return }
        startWithAccessibilityPermissionsChecker(nil)
    }

    @objc func sessionDidResign(notification: NSNotification) {
        permissionRecoveryTimer?.invalidate()
        permissionRecoveryTimer = nil
        LogiCenter.shared.stop()
        ScrollCore.shared.disable()
        ButtonCore.shared.disable()
    }

    // 辅助功能权限在运行时被撤销 (可能由多个 Interceptor 同时触发, 此方法必须幂等)
    @objc func handleAccessibilityPermissionLost() {
        guard ScrollCore.shared.isActive || ButtonCore.shared.isActive else { return }
        NSLog("Accessibility permission lost at runtime, disabling cores")
        LogiCenter.shared.stop()
        ScrollCore.shared.disable()
        ButtonCore.shared.disable()
        Toast.show(
            MTLocalized("Accessibility permission lost, MacTool has been paused", comment: ""),
            style: .warning,
            duration: 5.0
        )
        permissionRecoveryTimer?.invalidate()
        permissionRecoveryTimer = Timer.scheduledTimer(
            timeInterval: 2.0,
            target: self,
            selector: #selector(startWithAccessibilityPermissionsChecker(_:)),
            userInfo: nil,
            repeats: true
        )
    }

    /// HID++ 设备打开被 TCC 拒绝时，不能把整个滚动核心误判为已失效：基于
    /// CGEvent 的平滑滚动仍可能可用。单独提示「输入监控」权限，且不再静默继续
    /// 对该设备发送 HID 报文。
    @objc private func handleHIDDeviceAccessDenied() {
        guard isEnabled, Utils.isHadAccessibilityPermissions() else { return }
        AppPermissions.shared.reportDeviceAccessDenied()
    }

    @objc private func retryHIDDeviceAccess() {
        guard isEnabled else { return }
        guard Utils.isHadAccessibilityPermissions() else {
            AppPermissions.shared.refresh()
            return
        }

        // Recreate the manager so macOS evaluates the newly granted TCC decision.
        AppPermissions.shared.markDeviceAccessRecovered()
        LogiCenter.shared.stop()
        LogiCenter.shared.start()
    }
}
