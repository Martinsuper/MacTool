#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
import Foundation
import Observation

/// One successful upload, kept so a recent link can be found again.
struct UploadRecord: Codable, Identifiable, Equatable {
    var id = UUID()
    var url: String
    var fileName: String
    var provider: String
    var byteCount: Int
    var createdAt = Date()

    var providerLabel: String {
        ScreenshotUpload(rawValue: provider)?.label ?? provider
    }
}

/// Newest-first upload history persisted as a small JSON file. The file lives
/// next to the clipboard database and is replaced atomically on every change.
@MainActor
@Observable
final class UploadHistory {
    static let shared = UploadHistory()
    static let limit = 200
    static let recentLimit = 10

    nonisolated static var defaultStore: URL {
        NativeFeatureStorage.directory(for: .screenshot).appendingPathComponent("upload-history.json")
    }

    private(set) var records: [UploadRecord] = []
    private(set) var lastError: String?
    private let store: URL

    init(store: URL = UploadHistory.defaultStore) {
        self.store = store
        load()
    }

    var recent: [UploadRecord] { Array(records.prefix(Self.recentLimit)) }

    func append(_ record: UploadRecord) {
        records.insert(record, at: 0)
        if records.count > Self.limit {
            records.removeLast(records.count - Self.limit)
        }
        persist()
    }

    func remove(_ id: UUID) {
        records.removeAll { $0.id == id }
        persist()
    }

    func clear() {
        records.removeAll()
        persist()
    }

    private func load() {
        guard let data = try? Data(contentsOf: store) else { return }
        do {
            records = try JSONDecoder().decode([UploadRecord].self, from: data)
        } catch {
            // A damaged file must never block uploads: keep it aside and start empty.
            let stamp = Int(Date().timeIntervalSince1970)
            let backup = store.deletingLastPathComponent()
                .appending(path: "upload-history.corrupt-\(stamp).json")
            try? FileManager.default.moveItem(at: store, to: backup)
            records = []
            lastError = "上传历史文件损坏，已备份为 \(backup.lastPathComponent) 并重新开始记录。"
        }
    }

    private func persist() {
        let directory = store.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(records).write(to: store, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.path)
            lastError = nil
        } catch {
            // History is a convenience: a write failure must not fail the upload.
            lastError = error.localizedDescription
        }
    }
}

#endif
