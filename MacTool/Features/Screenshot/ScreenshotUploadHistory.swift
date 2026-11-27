import Foundation
import Observation

/// One finished (or failed) upload, kept so the last few links can be found again.
struct UploadRecord: Identifiable, Codable, Equatable {
    var id = UUID()
    var provider: ScreenshotUpload
    var name: String
    var address: String = ""
    var bytes: Int
    var succeeded: Bool = true
    var message: String?
    var date = Date()
}

/// Newest-first upload list with a bounded size; the on-disk shape is just this value.
struct UploadHistory: Codable, Equatable {
    static let limit = 200

    private(set) var records: [UploadRecord]

    init(records: [UploadRecord] = []) {
        self.records = records
    }

    mutating func add(_ record: UploadRecord) {
        records.insert(record, at: 0)
        if records.count > Self.limit {
            records.removeLast(records.count - Self.limit)
        }
    }

    mutating func remove(_ id: UUID) {
        records.removeAll { $0.id == id }
    }

    mutating func removeAll() {
        records.removeAll()
    }
}

@MainActor
@Observable
final class UploadHistoryStore {
    static let shared = UploadHistoryStore()
    static let defaultsKey = "screenshot.uploadHistory"

    private let defaults: UserDefaults
    private(set) var history: UploadHistory

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode(UploadHistory.self, from: data) {
            history = decoded
        } else {
            history = UploadHistory()
        }
    }

    var records: [UploadRecord] { history.records }

    func record(provider: ScreenshotUpload, name: String, address: String = "", bytes: Int,
                error: Error? = nil, date: Date = Date()) {
        history.add(UploadRecord(provider: provider, name: name, address: address, bytes: bytes,
                                 succeeded: error == nil, message: error?.localizedDescription, date: date))
        persist()
    }

    func remove(_ id: UUID) {
        history.remove(id)
        persist()
    }

    func clear() {
        history.removeAll()
        persist()
    }

    private func persist() {
        defaults.set(try? JSONEncoder().encode(history), forKey: Self.defaultsKey)
    }
}
