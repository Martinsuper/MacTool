//
// ReviewWindowManager+Persistence.swift
// MacTool 插件平台 · MarkReview 插件 · Runtime
//
// 窗口状态持久化（自 ReviewWindowManager 拆出）：
// ~/.mark-review/window-state.json 的读写，仅主窗重启恢复。
//
import Foundation

extension ReviewWindowManager {
    // MARK: - 持久化（~/.mark-review/window-state.json，仅主窗重启恢复）

    static func loadPersistedState() -> [String: WindowMetaState] {
        guard let data = try? Data(contentsOf: MarkReviewPaths.windowStateURL) else { return [:] }
        return (try? JSONDecoder().decode([String: WindowMetaState].self, from: data)) ?? [:]
    }

    func saveWindowState() {
        guard let data = try? JSONEncoder().encode(metas) else { return }
        try? FileManager.default.createDirectory(at: MarkReviewPaths.markReviewDirectory, withIntermediateDirectories: true)
        try? data.write(to: MarkReviewPaths.windowStateURL, options: .atomic)
    }
}
