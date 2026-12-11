#if MACTOOL_FEATURE_CLIPBOARD || MACTOOL_UI_TEST_HOST
import Foundation

/// 控制器一次刷新所需的全量快照（条目/集合/关系/短语）。
struct ClipboardLibrarySnapshot: Sendable {
    var entries: [ClipEntry]
    var collections: [ClipCollection]
    var membership: [String: Set<String>]
    var phrases: [ClipPhrase]
}

extension ClipboardLibrary {
    // 以下 async 包装把同步库调用投递到 detached 任务；库内部经
    // SQLiteDatabase 串行队列执行，主线程只在结果回来后更新状态。
    // 同步 API 保持不变（管理协议与测试仍同步使用）。

    func loadSnapshotAsync() async throws -> ClipboardLibrarySnapshot {
        try await Task.detached(priority: .utility) { [self] in
            try ClipboardLibrarySnapshot(
                entries: entries(),
                collections: collections(),
                membership: membership(),
                phrases: phrases()
            )
        }.value
    }

    func searchAsync(_ query: String, limit: Int = 500) async throws -> [ClipEntry] {
        try await Task.detached(priority: .utility) { [self] in
            try search(query, limit: limit)
        }.value
    }

    func recordAsync(title: String, source: String, kind: ClipEntry.Kind, formats: [[String: Data]],
                     fingerprint: String, limit: Int, retentionDays: Int) async throws {
        try await Task.detached(priority: .utility) { [self] in
            try record(title: title, source: source, kind: kind, formats: formats,
                       fingerprint: fingerprint, limit: limit, retentionDays: retentionDays)
        }.value
    }

    func trimAsync(limit: Int, retentionDays: Int) async throws {
        try await Task.detached(priority: .utility) { [self] in
            try trim(limit: limit, retentionDays: retentionDays)
        }.value
    }

    func writeArchiveAsync(to url: URL) async throws {
        try await Task.detached(priority: .utility) { [self] in
            try writeArchive(to: url)
        }.value
    }

    func importArchiveAsync(_ archive: ClipboardArchive) async throws -> ClipboardImportSummary {
        try await Task.detached(priority: .utility) { [self] in
            try importArchive(archive)
        }.value
    }
}

#endif
