import AppKit
import Foundation

/// Search engines offered next to OCR results; the address is built locally so
/// nothing is sent until the user opens it in the browser.
enum ScreenshotSearchEngine: String, CaseIterable, Identifiable {
    case google, bing, baidu

    var id: Self { self }

    var label: String {
        switch self {
        case .google: "Google"
        case .bing: "Bing"
        case .baidu: "百度"
        }
    }

    private var host: String {
        switch self {
        case .google: "www.google.com"
        case .bing: "www.bing.com"
        case .baidu: "www.baidu.com"
        }
    }

    private var path: String {
        switch self {
        case .google: "/search"
        case .bing: "/search"
        case .baidu: "/s"
        }
    }

    private var queryName: String {
        switch self {
        case .google, .bing: "q"
        case .baidu: "wd"
        }
    }

    func url(for query: String) -> URL? {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return URL(string: "https://\(host)\(path)?\(queryName)=\(Self.encode(text))")
    }

    @MainActor
    func open(_ query: String) {
        guard let url = url(for: query) else { return }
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
