#if MACTOOL_FEATURE_CLIPBOARD || MACTOOL_UI_TEST_HOST
import AppKit

/// 自动粘贴前等待目标应用成为前台应用。
///
/// 旧实现固定 `Task.sleep(80ms)` 后只检查一次前台应用：目标应用尚未激活时会静默失败，
/// 用户既没粘贴成功也没有任何反馈。这里改为「立即检查 + 有限次短重试」，
/// 并把前台应用查询与等待都做成注入点，便于用假时钟做确定性测试。
@MainActor
struct PasteActivationWaiter {
    struct Policy: Equatable {
        /// 最多检查次数（首次检查立即执行，不等待）。
        var maxAttempts: Int
        /// 两次检查之间的间隔。
        var retryInterval: Duration

        init(maxAttempts: Int = 8, retryInterval: Duration = .milliseconds(25)) {
            self.maxAttempts = maxAttempts
            self.retryInterval = retryInterval
        }

        static let `default` = Policy()
    }

    let policy: Policy
    private let frontmostPID: @MainActor () -> pid_t?
    private let sleep: @MainActor (Duration) async -> Void

    init(
        policy: Policy = .default,
        frontmostPID: @escaping @MainActor () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier },
        sleep: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.policy = policy
        self.frontmostPID = frontmostPID
        self.sleep = sleep
    }

    /// 等待 `pid` 成为前台应用。成功返回 `true`；重试耗尽或任务取消返回 `false`。
    func wait(for pid: pid_t) async -> Bool {
        guard policy.maxAttempts > 0 else { return false }
        for attempt in 1...policy.maxAttempts {
            if Task.isCancelled { return false }
            if frontmostPID() == pid { return true }
            if attempt < policy.maxAttempts {
                await sleep(policy.retryInterval)
            }
        }
        return false
    }
}

#endif
