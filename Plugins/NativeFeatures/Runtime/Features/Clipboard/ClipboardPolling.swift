import AppKit

/// 剪贴板监听：自适应轮询节奏与采集判定。
///
/// 从 `ClipboardController` 拆出，保持类体长度在 SwiftLint 门禁之内；
/// 行为与拆分前一致。

extension ClipboardController {
    func refreshTimer() {
        guard monitoring else { return }
        schedule = makeSchedule()
        scheduleNextPoll(in: schedule.delay(at: now))
    }

    func makeSchedule() -> ClipboardPollPolicy {
        let configured = min(10, max(0.1, preferences.double(forKey: "clipboardCheckInterval")))
        var policy = ClipboardPollPolicy(now: now)
        policy.activeInterval = configured
        policy.burstInterval = min(configured, max(0.05, configured * 0.66))
        policy.idleInterval = max(0.5, configured)
        return policy
    }

    /// One-shot timer instead of a repeating one: every cycle re-evaluates the
    /// adaptive interval, so a busy clipboard is polled quickly and an idle one
    /// is not.
    func scheduleNextPoll(in delay: TimeInterval) {
        timer?.invalidate()
        guard monitoring else { return }
        let next = Timer(timeInterval: delay, target: self, selector: #selector(pollPasteboard), userInfo: nil, repeats: false)
        next.tolerance = delay * 0.2
        timer = next
        RunLoop.main.add(next, forMode: .common)
    }

    private func captureIfEligible() {
        guard !preferences.bool(forKey: "ignoreEvents") else {
            if preferences.bool(forKey: "ignoreOnlyNextEvent") {
                preferences.set(false, forKey: "ignoreOnlyNextEvent")
                preferences.set(false, forKey: "ignoreEvents")
            }
            return
        }
        guard let library else { return }
        let source = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        let excludedApps = preferences.stringArray(forKey: "ignoredApps") ?? []
        let allowlist = preferences.bool(forKey: "ignoreAllAppsExceptListed")
        guard allowlist == excludedApps.contains(source) else { return }
        guard let capture = ClipboardCapture.read(pasteboard, preferences: preferences) else { return }
        do {
            try library.record(title: capture.title, source: source, kind: capture.kind,
                               formats: capture.items, fingerprint: capture.fingerprint,
                               limit: historyLimit, retentionDays: retentionDays)
            entriesStale = true
            if panel?.isVisible == true { reload() }
        } catch {
            operationError = error.localizedDescription
        }
    }

    /// Timer callback: detects a pasteboard change and re-arms the next poll.
    @objc private func pollPasteboard() {
        Task { @MainActor [weak self] in await self?.settingsSync?.syncFromStoreThrottled() }
        capturePendingChange()
        scheduleNextPoll(in: schedule.delay(at: now))
    }

    /// Opening history should include the latest copy even before the next idle poll.
    func capturePendingChange() {
        let generation = pasteboard.changeCount
        if generation != lastPasteboardChange {
            lastPasteboardChange = generation
            schedule.noteChange(at: now)
            captureIfEligible()
        }
    }
}
