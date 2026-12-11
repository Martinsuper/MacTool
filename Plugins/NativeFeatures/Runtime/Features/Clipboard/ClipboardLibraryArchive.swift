#if MACTOOL_FEATURE_CLIPBOARD || MACTOOL_UI_TEST_HOST
import Foundation

/// 剪贴板归档：导出/导入历史、置顶、集合与短语。

extension ClipboardLibrary {
    /// Snapshot of the whole library, including pasteboard payloads, pins,
    /// collections and quick phrases, ready to be serialized.
    func makeArchive() throws -> ClipboardArchive {
        var entryRows = try database.rows("""
            SELECT id,title,origin,created,last_used,pinned,kind,fingerprint FROM entry ORDER BY created
            """) { row in
            ClipboardArchive.Entry(id: row.string(0), title: row.string(1), source: row.string(2),
                                   created: row.double(3), lastUsed: row.double(4), pinned: row.integer(5) != 0,
                                   kind: row.string(6), fingerprint: row.string(7).isEmpty ? nil : row.string(7),
                                   formats: [])
        }
        let payloads = try database.rows("SELECT entry_id,position,uti,payload FROM format ORDER BY entry_id,position,rowid") {
            ($0.string(0), Int($0.integer(1)), $0.string(2), $0.data(3))
        }
        var grouped: [String: [Int: [String: Data]]] = [:]
        for (entry, position, uti, payload) in payloads {
            grouped[entry, default: [:]][position, default: [:]][uti] = payload
        }
        for index in entryRows.indices {
            guard let items = grouped[entryRows[index].id] else { continue }
            entryRows[index].formats = items.keys.sorted().compactMap { items[$0] }
        }
        let collections = try collections().map { ClipboardArchive.Collection(id: $0.id, name: $0.name) }
        let links = try database.rows("SELECT collection_id,entry_id FROM membership") {
            ClipboardArchive.Membership(collection: $0.string(0), entry: $0.string(1))
        }
        let phrases = try phrases().map { ClipboardArchive.Phrase(id: $0.id, trigger: $0.trigger, values: $0.values) }
        return ClipboardArchive(entries: entryRows, collections: collections, membership: links, phrases: phrases)
    }

    func writeArchive(to url: URL) throws {
        try makeArchive().encoded().write(to: url, options: .atomic)
    }

    func importArchive(_ archive: ClipboardArchive) throws -> ClipboardImportSummary {
        guard archive.isSupported else { throw ClipboardDataError.unsupportedArchive }
        var summary = ClipboardImportSummary()
        try database.transaction {
            for entry in archive.entries {
                if let fingerprint = entry.fingerprint {
                    try database.run("UPDATE entry SET fingerprint=NULL WHERE fingerprint=? AND id<>?",
                                     [.text(fingerprint), .text(entry.id)])
                }
                try database.run("""
                    INSERT INTO entry (id,title,origin,created,last_used,pinned,kind,fingerprint,search)
                    VALUES (?,?,?,?,?,?,?,?,?)
                    ON CONFLICT(id) DO UPDATE SET title=excluded.title, origin=excluded.origin,
                        created=excluded.created, last_used=excluded.last_used, pinned=excluded.pinned,
                        kind=excluded.kind, fingerprint=excluded.fingerprint, search=excluded.search
                    """,
                                 [.text(entry.id), .text(entry.title), .text(entry.source), .real(entry.created),
                                  .real(entry.lastUsed), .integer(entry.pinned ? 1 : 0), .text(entry.kind),
                                  entry.fingerprint.map(SQLiteDatabase.Value.text) ?? .null,
                                  .text(ClipboardSearchTokenizer.indexed(entry.title))])
                try database.run("DELETE FROM format WHERE entry_id=?", [.text(entry.id)])
                for (position, item) in entry.formats.enumerated() {
                    for type in item.keys.sorted() {
                        guard let data = item[type] else { continue }
                        try database.run("INSERT INTO format (entry_id, position, uti, payload) VALUES (?,?,?,?)",
                                         [.text(entry.id), .integer(Int64(position)), .text(type), .blob(data)])
                    }
                }
                summary.entries += 1
            }
            for collection in archive.collections {
                try database.run("INSERT INTO collection (id, name) VALUES (?,?) ON CONFLICT(id) DO UPDATE SET name=excluded.name",
                                 [.text(collection.id), .text(collection.name)])
                summary.collections += 1
            }
            for link in archive.membership {
                try database.run("""
                    INSERT OR IGNORE INTO membership (collection_id, entry_id)
                    SELECT ?,? WHERE EXISTS(SELECT 1 FROM entry WHERE id=?)
                    AND EXISTS(SELECT 1 FROM collection WHERE id=?)
                    """, [.text(link.collection), .text(link.entry), .text(link.entry), .text(link.collection)])
            }
            for phrase in archive.phrases {
                try database.run("INSERT INTO phrase (id, trigger) VALUES (?,?) ON CONFLICT(id) DO UPDATE SET trigger=excluded.trigger",
                                 [.text(phrase.id), .text(phrase.trigger)])
                try database.run("DELETE FROM phrase_value WHERE phrase_id=?", [.text(phrase.id)])
                for (index, value) in phrase.values.enumerated() {
                    try database.run("INSERT INTO phrase_value (phrase_id, position, value) VALUES (?,?,?)",
                                     [.text(phrase.id), .integer(Int64(index)), .text(value)])
                }
                summary.phrases += 1
            }
        }
        return summary
    }
}

#endif
