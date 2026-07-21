import Foundation

// A single text transform (uppercase, JSON pretty-print, Base64, …). Pure and
// local: `apply` maps text→text; `canApply` lets the action panel surface the
// most relevant transforms first (e.g. JSON prettify floats up for JSON input).
struct TextTransform: Identifiable {
  let id: String
  let title: String
  let systemImage: String
  let canApply: (String) -> Bool
  let apply: (String) -> String?

  static let all: [TextTransform] = [
    TextTransform(
      id: "uppercase", title: "UPPERCASE", systemImage: "arrow.up",
      canApply: { $0.contains { $0.isLowercase } },
      apply: { $0.uppercased() }
    ),
    TextTransform(
      id: "lowercase", title: "lowercase", systemImage: "arrow.down",
      canApply: { $0.contains { $0.isUppercase } },
      apply: { $0.lowercased() }
    ),
    TextTransform(
      id: "capitalize", title: "Capitalize Words", systemImage: "textformat",
      canApply: { _ in true },
      apply: { $0.capitalized }
    ),
    TextTransform(
      id: "trim", title: "Trim Whitespace", systemImage: "scissors",
      canApply: { $0.first?.isWhitespace == true || $0.last?.isWhitespace == true || $0.contains("\n\n") },
      apply: { text in
        let lines = text.components(separatedBy: .newlines)
          .map { $0.trimmingCharacters(in: .whitespaces) }
        // collapse runs of blank lines, then trim outer whitespace
        var out: [String] = []
        var lastBlank = false
        for line in lines {
          let blank = line.isEmpty
          if blank && lastBlank { continue }
          out.append(line)
          lastBlank = blank
        }
        return out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
      }
    ),
    TextTransform(
      id: "snakeToCamel", title: "snake_case → camelCase", systemImage: "arrow.right",
      canApply: { $0.contains("_") },
      apply: { Self.snakeToCamel($0) }
    ),
    TextTransform(
      id: "camelToSnake", title: "camelCase → snake_case", systemImage: "arrow.left",
      canApply: { $0.contains { $0.isUppercase } && !$0.contains(" ") },
      apply: { Self.camelToSnake($0) }
    ),
    TextTransform(
      id: "jsonPretty", title: "JSON: Prettify", systemImage: "curlybraces",
      canApply: { Self.looksLikeJSON($0) },
      apply: { Self.reformatJSON($0, pretty: true) }
    ),
    TextTransform(
      id: "jsonMinify", title: "JSON: Minify", systemImage: "curlybraces",
      canApply: { Self.looksLikeJSON($0) },
      apply: { Self.reformatJSON($0, pretty: false) }
    ),
    TextTransform(
      id: "base64Encode", title: "Base64: Encode", systemImage: "lock",
      canApply: { _ in true },
      apply: { $0.data(using: .utf8)?.base64EncodedString() }
    ),
    TextTransform(
      id: "base64Decode", title: "Base64: Decode", systemImage: "lock.open",
      canApply: { Self.looksLikeBase64($0) },
      apply: { text in
        guard let data = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let decoded = String(data: data, encoding: .utf8) else { return nil }
        return decoded
      }
    ),
    TextTransform(
      id: "urlEncode", title: "URL: Encode", systemImage: "link",
      canApply: { _ in true },
      apply: { $0.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) }
    ),
    TextTransform(
      id: "urlDecode", title: "URL: Decode", systemImage: "link",
      canApply: { $0.contains("%") },
      apply: { $0.removingPercentEncoding }
    ),
    TextTransform(
      id: "calculate", title: "Calculate", systemImage: "equal.square",
      canApply: { Self.looksLikeExpression($0) },
      apply: { Self.calculate($0) }
    )
  ]

  // Transforms whose `canApply` matches come first (stable), so context-relevant
  // actions (JSON prettify for JSON, etc.) rise to the top of the panel.
  static func ordered(for text: String) -> [TextTransform] {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return all.enumerated().sorted { lhs, rhs in
      let lApplies = lhs.element.canApply(trimmed)
      let rApplies = rhs.element.canApply(trimmed)
      if lApplies != rApplies { return lApplies }
      return lhs.offset < rhs.offset
    }.map(\.element)
  }

  // MARK: - Helpers

  private static func snakeToCamel(_ s: String) -> String {
    let parts = s.components(separatedBy: "_")
    guard let first = parts.first else { return s }
    return first + parts.dropFirst().map { $0.capitalized }.joined()
  }

  private static func camelToSnake(_ s: String) -> String {
    var out = ""
    for ch in s {
      if ch.isUppercase {
        out += "_" + ch.lowercased()
      } else {
        out.append(ch)
      }
    }
    return out.hasPrefix("_") ? String(out.dropFirst()) : out
  }

  private static func looksLikeJSON(_ s: String) -> Bool {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return (t.hasPrefix("{") && t.hasSuffix("}")) || (t.hasPrefix("[") && t.hasSuffix("]"))
  }

  private static func reformatJSON(_ s: String, pretty: Bool) -> String? {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let data = t.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
      return nil
    }
    var options: JSONSerialization.WritingOptions = [.fragmentsAllowed, .sortedKeys]
    if pretty { options.insert(.prettyPrinted) }
    guard let out = try? JSONSerialization.data(withJSONObject: object, options: options) else { return nil }
    return String(data: out, encoding: .utf8)
  }

  private static func looksLikeBase64(_ s: String) -> Bool {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    guard t.count >= 8, t.count % 4 == 0 else { return false }
    let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=")
    return t.unicodeScalars.allSatisfy { allowed.contains($0) }
  }

  private static func looksLikeExpression(_ s: String) -> Bool {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.isEmpty, t.count < 100 else { return false }
    let allowed = CharacterSet(charactersIn: "0123456789+-*/(). %")
    guard t.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
    return t.contains(where: { "+-*/".contains($0) })
  }

  private static func calculate(_ s: String) -> String? {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    // NSExpression handles arithmetic; guard against selector-style input.
    guard looksLikeExpression(t) else { return nil }
    let expr = NSExpression(format: t)
    guard let value = expr.expressionValue(with: nil, context: nil) as? NSNumber else { return nil }
    return value.stringValue
  }
}
