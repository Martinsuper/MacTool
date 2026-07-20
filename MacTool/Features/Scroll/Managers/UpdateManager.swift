//  UpdateManager.swift
//  In MacTool the auto-update path is disabled: the merged app has no appcast
//  feed of its own; the original upstream feed would replace MacTool with a
//  standalone upstream app. Kept as a no-op shim so existing call sites compile.

import Cocoa

final class UpdateManager: NSObject {

    static let shared = UpdateManager()

    private override init() {
        super.init()
        NSLog("Module initialized: UpdateManager (updates disabled in MacTool)")
    }
}

extension UpdateManager {

    func scheduleCheckOnAppStartIfNeeded() {
        // No-op: MacTool has no update feed. See file header.
    }

    func checkForUpdates() {
        // No-op: MacTool has no update feed. See file header.
    }

    func checkForUpdatesInBackground() {
        // No-op: MacTool has no update feed. See file header.
    }
}

