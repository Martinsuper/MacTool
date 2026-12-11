#if MACTOOL_FEATURE_CLIPBOARD || MACTOOL_UI_TEST_HOST
import Foundation

enum ClipPhraseError: LocalizedError {
    case emptyTrigger, emptyValues, duplicateTrigger

    var errorDescription: String? {
        switch self {
        case .emptyTrigger: return "请输入触发词。"
        case .emptyValues: return "请至少填写一个候选内容。"
        case .duplicateTrigger: return "该触发词已存在，请编辑已有短语或使用其他触发词。"
        }
    }
}

extension ClipPhrase {
    func matches(_ query: String) -> Bool {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return !clean.isEmpty && trigger.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(clean) == .orderedSame
    }

    func validated() throws -> ClipPhrase {
        let trigger = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        let values = values.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !trigger.isEmpty else { throw ClipPhraseError.emptyTrigger }
        guard !values.isEmpty else { throw ClipPhraseError.emptyValues }
        return ClipPhrase(id: id, trigger: trigger, values: values)
    }
}

struct ClipPhraseCandidate: Identifiable {
    let phraseID: String
    let trigger: String
    let index: Int
    let value: String

    var id: String { "phrase:\(phraseID):\(index)" }

    static func matching(_ phrases: [ClipPhrase], query: String) -> [ClipPhraseCandidate] {
        phrases.filter { $0.matches(query) }.flatMap { phrase in
            phrase.values.enumerated().map { index, value in
                ClipPhraseCandidate(phraseID: phrase.id, trigger: phrase.trigger, index: index, value: value)
            }
        }
    }
}

extension ClipboardLibrary {
    func phrases() throws -> [ClipPhrase] {
        var records = try database.rows("SELECT id,trigger FROM phrase ORDER BY trigger COLLATE NOCASE") {
            ClipPhrase(id: $0.string(0), trigger: $0.string(1), values: [])
        }
        let values = try database.rows("SELECT phrase_id,value FROM phrase_value ORDER BY position") { ($0.string(0), $0.string(1)) }
        var byID: [String: [String]] = [:]
        for (id, value) in values { byID[id, default: []].append(value) }
        for i in records.indices { records[i].values = byID[records[i].id] ?? [] }
        return records
    }

    func savePhrase(_ phrase: ClipPhrase) throws {
        let phrase = try phrase.validated()
        try database.transaction {
            guard try !phrases().contains(where: { $0.id != phrase.id && $0.matches(phrase.trigger) }) else {
                throw ClipPhraseError.duplicateTrigger
            }
            try database.run("INSERT INTO phrase (id, trigger) VALUES (?,?) ON CONFLICT(id) DO UPDATE SET trigger=excluded.trigger",
                             [.text(phrase.id), .text(phrase.trigger)])
            try database.run("DELETE FROM phrase_value WHERE phrase_id=?", [.text(phrase.id)])
            for (index, value) in phrase.values.enumerated() {
                try database.run("INSERT INTO phrase_value (phrase_id, position, value) VALUES (?,?,?)",
                                 [.text(phrase.id), .integer(Int64(index)), .text(value)])
            }
        }
    }

    func deletePhrase(_ id: String) throws {
        try database.run("DELETE FROM phrase WHERE id=?", [.text(id)])
    }
}

extension ClipboardController {
    @discardableResult
    func savePhrase(_ phrase: ClipPhrase) -> Bool {
        guard let library else { return false }
        do {
            try library.savePhrase(phrase)
            reload()
            return true
        } catch {
            operationError = error.localizedDescription
            return false
        }
    }
}

#endif
