#if MACTOOL_FEATURE_CLIPBOARD || MACTOOL_UI_TEST_HOST
import Foundation

/// Turns clipboard titles into FTS5 friendly text and user queries into MATCH
/// expressions.
///
/// SQLite's built-in `unicode61` tokenizer treats a run of CJK characters as a
/// single token, which makes Chinese substring search impossible. The index
/// instead stores one token per CJK character (`"中文搜索"` → `"中 文 搜 索"`),
/// so a query can be matched as an ordered phrase with a prefix on the last
/// character. Latin words stay whole and are matched as prefixes.
enum ClipboardSearchTokenizer {
    /// CJK ideographs, kana and hangul, where every character is meaningful and
    /// there are no spaces between words.
    static let ideographicRanges: [ClosedRange<UInt32>] = [
        0x2E80...0x2EFF, 0x3040...0x30FF, 0x3100...0x312F, 0x31F0...0x31FF,
        0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF66...0xFF9F,
        0xAC00...0xD7AF, 0x20000...0x2FA1F
    ]

    static func isIdeographic(_ scalar: Unicode.Scalar) -> Bool {
        ideographicRanges.contains { $0.contains(scalar.value) }
    }

    /// Indexed form: lowercase, punctuation collapsed to single spaces and
    /// ideographs separated by spaces.
    static func indexed(_ text: String) -> String {
        var output = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in text.lowercased().unicodeScalars {
            if isIdeographic(scalar) {
                output.append(" ")
                output.append(scalar)
                pendingSpace = true
                continue
            }
            if CharacterSet.alphanumerics.contains(scalar) || isCombiningMark(scalar) {
                if pendingSpace, !output.isEmpty, output.last != " " { output.append(" ") }
                pendingSpace = false
                output.append(scalar)
            } else {
                pendingSpace = true
            }
        }
        return String(output).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Query form: every run of ideographs becomes an ordered phrase with a
    /// prefix on the last character (`"文 字"*`), every latin word becomes a
    /// prefix term (`"clip"*`). Only alphanumeric characters reach the MATCH
    /// expression, so FTS5 syntax characters in the query are inert.
    static func matchExpression(for query: String) -> String {
        var terms: [String] = []
        var ideographs: [Character] = []
        var latin = ""

        func flushIdeographs() {
            guard !ideographs.isEmpty else { return }
            terms.append("\"\(ideographs.map(String.init).joined(separator: " "))\"*")
            ideographs.removeAll(keepingCapacity: true)
        }
        func flushLatin() {
            guard !latin.isEmpty else { return }
            terms.append("\"\(latin)\"*")
            latin = ""
        }

        for character in query.lowercased() {
            let scalars = character.unicodeScalars
            if scalars.count == 1, let scalar = scalars.first, isIdeographic(scalar) {
                flushLatin()
                ideographs.append(character)
            } else if scalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || isCombiningMark($0) }) {
                flushIdeographs()
                latin.append(character)
            } else {
                flushIdeographs()
                flushLatin()
            }
        }
        flushIdeographs()
        flushLatin()
        return terms.joined(separator: " ")
    }

    private static func isCombiningMark(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.nonBaseCharacters.contains(scalar)
    }
}

#endif
