#if MACTOOL_FEATURE_CLIPBOARD || MACTOOL_UI_TEST_HOST
import Foundation

/// 剪贴板检索：FTS5 查询与匹配表达式。

extension ClipboardLibrary {
    /// FTS5 powered search: Chinese substring and latin prefix matching in a
    /// single indexed query. Falls back to a substring scan if SQLite refuses
    /// the MATCH expression, so a search never fails silently.
    func search(_ query: String, limit: Int = 500) throws -> [ClipEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return try entries() }
        let match = ClipboardSearchTokenizer.matchExpression(for: trimmed)
        guard !match.isEmpty else { return [] }
        do {
            return try database.rows("""
                SELECT e.id,e.title,e.origin,e.last_used,e.pinned,e.kind
                FROM entry_fts JOIN entry AS e ON e.rowid=entry_fts.rowid
                WHERE entry_fts MATCH ?
                ORDER BY e.pinned DESC, e.last_used DESC LIMIT ?
                """, [.text(match), .integer(Int64(max(1, limit)))]) { Self.entry(from: $0) }
        } catch {
            return try database.rows("""
                SELECT id,title,origin,last_used,pinned,kind FROM entry
                WHERE instr(lower(title), lower(?)) > 0
                ORDER BY pinned DESC,last_used DESC LIMIT ?
                """, [.text(trimmed), .integer(Int64(max(1, limit)))]) { Self.entry(from: $0) }
        }
    }
}

#endif
