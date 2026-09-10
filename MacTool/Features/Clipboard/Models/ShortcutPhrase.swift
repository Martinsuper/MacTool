import Foundation
import SwiftData

@Model
final class ShortcutPhrase {
  var id: UUID = UUID()
  var trigger: String = ""
  var normalizedTrigger: String = ""
  var createdAt: Date = Date.now
  var updatedAt: Date = Date.now

  @Relationship(deleteRule: .cascade, inverse: \ShortcutPhraseCandidate.phrase)
  var candidates: [ShortcutPhraseCandidate] = []

  init(trigger: String, candidates: [ShortcutPhraseCandidate] = []) {
    self.trigger = trigger
    normalizedTrigger = Self.normalize(trigger)
    self.candidates = candidates
  }

  static func normalize(_ trigger: String) -> String {
    trigger
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .folding(options: .caseInsensitive, locale: .current)
  }

  var sortedCandidates: [ShortcutPhraseCandidate] {
    candidates.sorted {
      if $0.createdAt == $1.createdAt {
        return $0.id.uuidString < $1.id.uuidString
      }
      return $0.createdAt < $1.createdAt
    }
  }
}

@Model
final class ShortcutPhraseCandidate {
  var id: UUID = UUID()
  var content: String = ""
  var createdAt: Date = Date.now
  var phrase: ShortcutPhrase?

  init(content: String) {
    self.content = content
  }
}
