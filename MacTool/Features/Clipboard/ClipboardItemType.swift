import AppKit
import Foundation

// Content-type facet used by the filter bar under the search field.
// `matches` reuses the decorator's existing type predicates so the model
// stays the single source of truth — no new persisted fields.
enum ClipboardItemType: String, CaseIterable, Identifiable {
  case all
  case text
  case link
  case image
  case file
  case color

  var id: Self { self }

  var systemImage: String {
    switch self {
    case .all: return "square.grid.2x2"
    case .text: return "textformat"
    case .link: return "link"
    case .image: return "photo"
    case .file: return "doc"
    case .color: return "paintpalette"
    }
  }

  var description: String {
    switch self {
    case .all: return "All"
    case .text: return "Text"
    case .link: return "Link"
    case .image: return "Image"
    case .file: return "File"
    case .color: return "Color"
    }
  }

  private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

  func matches(_ item: HistoryItemDecorator) -> Bool {
    switch self {
    case .all:
      return true
    case .image:
      return item.hasImage
    case .file:
      return !item.item.fileURLs.isEmpty
    case .color:
      return item.colorSwatch != nil
    case .link:
      return item.isLinkContent
    case .text:
      // Plain text = has textual content and is none of the richer facets.
      return !item.hasImage
        && item.item.fileURLs.isEmpty
        && item.colorSwatch == nil
        && !item.isLinkContent
        && !item.title.isEmpty
    }
  }

  // Link detection is the one facet expensive enough to cache (NSDataDetector).
  // The decorator caches the result via `isLinkContent`; this stays the single
  // source of truth for the actual detection.
  static func isLink(_ item: HistoryItemDecorator) -> Bool {
    #if DEBUG
    let t0 = Date()
    defer {
      let ms = Date().timeIntervalSince(t0) * 1000
      if ms > 30 {
        probeLog("[PerfProbe] ClipboardItemType.isLink \(Int(ms))ms")
      }
    }
    #endif
    guard !item.hasImage, item.item.fileURLs.isEmpty else { return false }
    let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, text.count < 2_000, let detector = linkDetector else { return false }

    let range = NSRange(text.startIndex..., in: text)
    guard let match = detector.firstMatch(in: text, options: [], range: range),
          let url = match.url,
          let scheme = url.scheme?.lowercased(),
          scheme == "http" || scheme == "https" else {
      return false
    }
    // Require the match to span (essentially) the whole entry so prose that
    // merely contains a URL doesn't get classed as a link.
    return match.range.length >= range.length - 1
  }
}
