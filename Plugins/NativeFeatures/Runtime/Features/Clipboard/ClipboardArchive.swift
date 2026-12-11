#if MACTOOL_FEATURE_CLIPBOARD || MACTOOL_UI_TEST_HOST
import Foundation

/// Portable clipboard history archive. Everything needed to restore pinned
/// entries, collections, membership and quick phrases is included; pasteboard
/// payloads are stored base64 encoded by `JSONEncoder`.
struct ClipboardArchive: Codable, Sendable {
    struct Entry: Codable, Sendable {
        var id: String
        var title: String
        var source: String
        var created: Double
        var lastUsed: Double
        var pinned: Bool
        var kind: String
        var fingerprint: String?
        var formats: [[String: Data]]
    }

    struct Collection: Codable, Sendable {
        var id: String
        var name: String
    }

    struct Membership: Codable, Sendable {
        var collection: String
        var entry: String
    }

    struct Phrase: Codable, Sendable {
        var id: String
        var trigger: String
        var values: [String]
    }

    var version: Int = 1
    var exportedAt: Date = Date()
    var app: String = "MacTool"
    var entries: [Entry] = []
    var collections: [Collection] = []
    var membership: [Membership] = []
    var phrases: [Phrase] = []

    init(entries: [Entry] = [], collections: [Collection] = [], membership: [Membership] = [],
         phrases: [Phrase] = [], exportedAt: Date = Date()) {
        self.entries = entries
        self.collections = collections
        self.membership = membership
        self.phrases = phrases
        self.exportedAt = exportedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        exportedAt = try container.decodeIfPresent(Date.self, forKey: .exportedAt) ?? Date()
        app = try container.decodeIfPresent(String.self, forKey: .app) ?? "MacTool"
        entries = try container.decodeIfPresent([Entry].self, forKey: .entries) ?? []
        collections = try container.decodeIfPresent([Collection].self, forKey: .collections) ?? []
        membership = try container.decodeIfPresent([Membership].self, forKey: .membership) ?? []
        phrases = try container.decodeIfPresent([Phrase].self, forKey: .phrases) ?? []
    }

    static let supportedVersion = 1

    var isSupported: Bool { version <= Self.supportedVersion }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    static func decode(_ data: Data) throws -> ClipboardArchive {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ClipboardArchive.self, from: data)
    }
}

struct ClipboardImportSummary: Equatable, Sendable {
    var entries = 0
    var collections = 0
    var phrases = 0

    var description: String {
        "导入 \(entries) 条记录、\(collections) 个集合、\(phrases) 条短语"
    }
}

#endif
