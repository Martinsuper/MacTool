import AppKit

/// 单实例保护的判定逻辑：从运行中的应用里找出「另一个」同 bundle id 的实例。
///
/// 与 AppKit 解耦，便于确定性测试；激活既有实例并退出的副作用在 `HostSingleInstanceGuard`。
struct HostSingleInstanceDetector {
    struct RunningInstance: Equatable {
        let bundleIdentifier: String?
        let processIdentifier: pid_t
        let launchedAt: Date?
    }

    /// 返回最早已启动的同 bundle id 其他实例；不存在时返回 `nil`。
    ///
    /// 取最早启动的实例可避免两个新实例互相把对方当作既有实例而反复退出。
    static func existingInstance(
        bundleIdentifier: String,
        ownPID: pid_t,
        running: [RunningInstance]
    ) -> RunningInstance? {
        running
            .filter { $0.bundleIdentifier == bundleIdentifier && $0.processIdentifier != ownPID }
            .min { ($0.launchedAt ?? .distantFuture) < ($1.launchedAt ?? .distantFuture) }
    }
}

/// 双开会导致全局热键注册失败、事件 tap 互相抢占，因此二次启动只激活既有实例后退出。
@MainActor
enum HostSingleInstanceGuard {
    /// 二次启动的激活意图（纯函数）：管理页参数优先，其次设置参数，
    /// 其余回落管理页（与既有实例首启时的参数口径一致）。
    static func activationAction(forArguments arguments: [String]) -> String {
        if arguments.contains("--show-plugin-management") { return "management" }
        if arguments.contains("--show-settings") { return "settings" }
        return "management"
    }

    /// 激活通知的用户信息：把二次启动参数意图带给既有实例。
    static func activationUserInfo(forArguments arguments: [String]) -> [String: String] {
        ["mactoolHostAction": activationAction(forArguments: arguments)]
    }

    /// 已有实例在运行时激活它并返回 `true`，调用方应立即退出且不要再初始化功能。
    static func activateExistingInstanceIfNeeded() -> Bool {
        guard let bundleIdentifier = Bundle.main.bundleIdentifier else { return false }
        let running = NSWorkspace.shared.runningApplications.map {
            HostSingleInstanceDetector.RunningInstance(
                bundleIdentifier: $0.bundleIdentifier,
                processIdentifier: $0.processIdentifier,
                launchedAt: $0.launchDate
            )
        }
        guard
            let existing = HostSingleInstanceDetector.existingInstance(
                bundleIdentifier: bundleIdentifier,
                ownPID: ProcessInfo.processInfo.processIdentifier,
                running: running
            ),
            let application = NSRunningApplication(processIdentifier: existing.processIdentifier)
        else { return false }

        application.activate(options: [.activateIgnoringOtherApps])
        // LSUIElement 应用仅 activate 不会显示任何窗口，通知既有实例把对应页面带到前台；
        // 用户信息携带本次启动参数意图，`--show-settings` 二次启动应开设置页而非管理页。
        DistributedNotificationCenter.default().post(
            name: .macToolHostActivateExistingInstance, object: nil,
            userInfo: activationUserInfo(forArguments: CommandLine.arguments))
        return true
    }
}

extension Notification.Name {
    static let macToolHostActivateExistingInstance = Notification.Name("com.mactool.MacTool.activateExistingInstance")
    /// 宿主进程内通知：状态栏标题槽配置已变更（设置页写入后发出，AppDelegate 据此重启刷新）。
    static let macToolStatusBarTitleConfigChanged = Notification.Name("com.mactool.MacTool.statusBarTitleConfigChanged")
}
