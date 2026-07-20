//  ScrollController.swift
//  MacTool
//  Booted by MacToolAppDelegate. Preserves the CGEventTap-based scroll/button
//  interception, Logi/HID integration, and accessibility-permission lifecycle.
//  The single-instance guard (preventMultiRunning) is intentionally dropped —
//  MacTool is the single process now.

import Cocoa

final class ScrollController: NSObject, Feature {
    let id: FeatureID = .scroll
    let title = "Smooth Scrolling"

    var isEnabled: Bool {
        get { FeatureFlags.isEnabled(.scroll) }
        set { FeatureFlags.setEnabled(.scroll, newValue) }
    }

    // 防抖定时器: 显示器参数变化通知
    private var screenChangeTimer: Timer?
    // 权限恢复轮询定时器
    private var permissionRecoveryTimer: Timer?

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

        // 监听用户切换, 在切换用户 session 时停止运行
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(sessionDidActive),
            name: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(sessionDidResign),
            name: NSWorkspace.sessionDidResignActiveNotification,
            object: nil
        )
        // 监听系统休眠/唤醒, 复用 session 生命周期方法
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(sessionDidResign),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(sessionDidActive),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        // 监听显示器参数变化 (热插拔/分辨率/显示器休眠唤醒), 延迟重建 CVDisplayLink
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.screenChangeTimer?.invalidate()
            self?.screenChangeTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { _ in
                ScrollPoster.shared.recreateDisplayLink()
            }
        }
        // 监听辅助功能权限在运行时被撤销
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAccessibilityPermissionLost),
            name: .mtAccessibilityPermissionLost,
            object: nil
        )

        LogiCenter.shared.installBridge(LogiIntegrationBridge.shared)
        ShortcutExecutor.shared.scrollActionPort = ScrollCore.shared
        ShortcutExecutor.shared.modifierFlagsProvider = InputProcessor.shared
        LogiUsageBootstrap.installOptionsObservers()
        LogiUsageBootstrap.refreshAll()
        UpdateManager.shared.scheduleCheckOnAppStartIfNeeded()

        booted = true

        if isEnabled {
            start()
        }
    }

    func start() {
        guard booted else { return }
        startWithAccessibilityPermissionsChecker(nil)
    }

    func stop() {
        permissionRecoveryTimer?.invalidate()
        permissionRecoveryTimer = nil
        LogiCenter.shared.stop()
        ScrollCore.shared.disable()
        ButtonCore.shared.disable()
    }

    func openSettings() {
        UnifiedSettings.shared.show(.scrollScrolling)
    }

    func applicationWillTerminate() {
        guard AppRuntime.shouldRunAppStartupSideEffects else { return }
        LogiCenter.shared.stop()
        ScrollCore.shared.disable()
        ButtonCore.shared.disable()
        // 写入尚未 flush 的脏配置组
        Options.shared.flushPendingSaves()
    }

    // 检查是否有访问 accessibility 权限, 如果有则启动滚动处理, 并结束计时器
    @objc func startWithAccessibilityPermissionsChecker(_ timer: Timer?) {
        if let validTimer = timer {
            if Utils.isHadAccessibilityPermissions() {
                validTimer.invalidate()
                permissionRecoveryTimer = nil
                NSLog("First Initialization (Accessibility Authorization Needed)")
                ScrollCore.shared.enable()
                ButtonCore.shared.enable()
                LogiCenter.shared.start()
            }
        } else {
            if Utils.isHadAccessibilityPermissions() {
                NSLog("Regular Initialization")
                ScrollCore.shared.enable()
                ButtonCore.shared.enable()
                LogiCenter.shared.start()
            } else {
                // 如果应用不在辅助权限列表内, 则弹出引导窗口(SwiftUI)
                ScrollIntroductionWindow.show()
                permissionRecoveryTimer?.invalidate()
                permissionRecoveryTimer = Timer.scheduledTimer(
                    timeInterval: 10.0,
                    target: self,
                    selector: #selector(startWithAccessibilityPermissionsChecker(_:)),
                    userInfo: nil,
                    repeats: true
                )
            }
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
}
