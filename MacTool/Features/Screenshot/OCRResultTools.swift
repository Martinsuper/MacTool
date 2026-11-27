import AppKit
import Foundation

/// Search entry on the OCR result page. The address is built locally, so the
/// query only leaves the machine once the user opens it in the browser.
enum ScreenshotSearch {
    enum Engine: String, CaseIterable, Identifiable {
        case bing, baidu, google

        var id: Self { self }

        var label: String {
            switch self {
            case .bing: "Bing"
            case .baidu: "百度"
            case .google: "Google"
            }
        }

        private var address: String {
            switch self {
            case .bing: "https://www.bing.com/search?q="
            case .baidu: "https://www.baidu.com/s?wd="
            case .google: "https://www.google.com/search?q="
            }
        }

        func url(for query: String) -> URL? {
            let text = ScreenshotSearch.query(for: query)
            guard !text.isEmpty else { return nil }
            return URL(string: address + ScreenshotSearch.encode(text))
        }
    }

    static let defaultsKey = "screenshot.searchEngine"

    static var selected: Engine {
        get { Engine(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .bing }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
    }

    /// Collapses whitespace and newlines into single spaces, then caps the query
    /// so a long OCR block does not produce an unusable search URL.
    static func query(for text: String, limit: Int = 200) -> String {
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit))
    }

    static func url(for text: String, engine: Engine = selected) -> URL? {
        engine.url(for: text)
    }

    @MainActor
    static func open(_ text: String, using engine: Engine) {
        guard let url = url(for: text, engine: engine) else { return }
        NSWorkspace.shared.open(url)
    }

    /// Percent-encodes every byte outside the unreserved set, so `&`, `+`, `#`
    /// and non-ASCII text cannot break out of the query value.
    static func encode(_ string: String) -> String {
        let harmless = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~".utf8)
        return string.utf8.map { byte in
            harmless.contains(byte) ? String(UnicodeScalar(byte)) : String(format: "%%%02X", byte)
        }.joined()
    }
}

/// Holds the OCR result text plus the translation written back over it, so the
/// result page can show, copy, search and restore either version.
struct OCRResultText: Equatable {
    let original: String
    private(set) var current: String
    private(set) var translated: String?

    init(_ original: String) {
        self.original = original
        self.current = original
    }

    var isWrittenBack: Bool { current != original }
    var hasTranslation: Bool { translated != nil }

    mutating func applyTranslation(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        translated = trimmed
        current = trimmed
    }

    mutating func restoreOriginal() {
        current = original
    }

    mutating func clearTranslation() {
        translated = nil
        current = original
    }
}
