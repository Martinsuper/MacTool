#if MACTOOL_FEATURE_SCREENSHOT || MACTOOL_UI_TEST_HOST
import AppKit
import Foundation

/// Search engine offered on the OCR result page, per the M1 contract
/// (`SearchEngine { bing, google, baidu }`). The address is built locally, so the
/// query only leaves the machine when the user opens it in the browser.
enum SearchEngine: String, CaseIterable, Identifiable {
    case bing, google, baidu

    static let defaultsKey = "screenshot.searchEngine"

    var id: Self { self }

    var label: String {
        switch self {
        case .bing: "Bing"
        case .google: "Google"
        case .baidu: "百度"
        }
    }

    /// https only: a plain-http query URL would be readable on the network.
    private var address: String {
        switch self {
        case .bing: "https://www.bing.com/search?q="
        case .google: "https://www.google.com/search?q="
        case .baidu: "https://www.baidu.com/s?wd="
        }
    }

    func url(for query: String) -> URL? {
        let text = ScreenshotSearch.query(for: query)
        guard !text.isEmpty else { return nil }
        return URL(string: address + ScreenshotSearch.encode(text))
    }

    static var selected: Self {
        get { Self(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .bing }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
    }
}

/// Query normalisation shared by every engine.
enum ScreenshotSearch {
    /// Collapses whitespace and newlines into single spaces, then caps the query
    /// so a long OCR block does not produce an unusable search address.
    static func query(for text: String, limit: Int = 512) -> String {
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit))
    }

    static func url(for text: String, engine: SearchEngine = .selected) -> URL? {
        engine.url(for: text)
    }

    /// UI smoke installs this handler so clicking 搜索 never opens a browser.
    @MainActor
    static var testOpenHandler: ((String, SearchEngine) -> Void)?

    @MainActor
    static func open(_ text: String, using engine: SearchEngine) {
        if let testOpenHandler {
            testOpenHandler(text, engine)
            return
        }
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

/// OCR result state machine: the recognised text, the translation and whichever
/// of them the page currently displays, so the page can translate, write the
/// translation back over the result, copy it, search it and revert.
struct OCRResultModel: Equatable {
    enum State: Equatable {
        case idle, translating, translated, failed
    }

    let original: String
    private(set) var displayed: String
    private(set) var translated: String?
    var provider: String?
    var state: State = .idle

    init(_ original: String) {
        self.original = original
        self.displayed = original
    }

    var isWrittenBack: Bool { displayed != original }
    var hasTranslation: Bool { translated != nil }

    /// Writes the translation back over the result text; an empty translation is
    /// ignored so a failed or cleared request can never blank the result.
    mutating func writeBackTranslation(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        translated = trimmed
        displayed = trimmed
    }

    mutating func revertToOriginal() {
        displayed = original
    }

    mutating func clearTranslation() {
        translated = nil
        displayed = original
        state = .idle
    }

    @MainActor
    func copyDisplayed() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(displayed, forType: .string)
    }

    @MainActor
    func search(engine: SearchEngine = .selected) {
        ScreenshotSearch.open(displayed, using: engine)
    }
}

#endif
