import AppKit
import Foundation
@testable import NativeFeatureRuntime
import XCTest

final class ScreenshotResultToolsTests: XCTestCase {
    func testSearchURLPercentEncodesQuery() throws {
        let url = try XCTUnwrap(ScreenshotSearch.url(for: "MacTool & 截图 +1", engine: .bing))
        XCTAssertEqual(url.absoluteString,
                       "https://www.bing.com/search?q=MacTool%20%26%20%E6%88%AA%E5%9B%BE%20%2B1")
        XCTAssertNil(ScreenshotSearch.url(for: "   ", engine: .google))
        XCTAssertEqual(SearchEngine.baidu.url(for: "abc")?.host, "www.baidu.com")
        XCTAssertEqual(SearchEngine.google.url(for: "abc")?.absoluteString,
                       "https://www.google.com/search?q=abc")
        XCTAssertEqual(SearchEngine(rawValue: "bing"), .bing)
        XCTAssertTrue(SearchEngine.allCases.allSatisfy { $0.url(for: "abc")?.scheme == "https" })
    }

    func testSearchQueryCollapsesWhitespaceAndTruncates() {
        XCTAssertEqual(ScreenshotSearch.query(for: " hello\n  world\t!"), "hello world !")
        XCTAssertEqual(ScreenshotSearch.query(for: String(repeating: "a", count: 900)).count, 512)
        XCTAssertEqual(ScreenshotSearch.query(for: "abcdef", limit: 3), "abc")
        XCTAssertEqual(ScreenshotSearch.query(for: "  \n "), "")
    }

    func testTranslationWritesBackAndRestores() {
        var document = OCRResultModel("Hello world")
        XCTAssertEqual(document.state, .idle)
        XCTAssertFalse(document.isWrittenBack)
        XCTAssertEqual(document.displayed, "Hello world")

        document.provider = "deepseek"
        document.state = .translated
        document.writeBackTranslation("你好，世界")
        XCTAssertTrue(document.isWrittenBack)
        XCTAssertTrue(document.hasTranslation)
        XCTAssertEqual(document.displayed, "你好，世界")
        XCTAssertEqual(document.original, "Hello world")
        XCTAssertEqual(document.provider, "deepseek")

        document.revertToOriginal()
        XCTAssertFalse(document.isWrittenBack)
        XCTAssertEqual(document.displayed, "Hello world")
        XCTAssertEqual(document.translated, "你好，世界")

        document.clearTranslation()
        XCTAssertNil(document.translated)
        XCTAssertEqual(document.displayed, "Hello world")
        XCTAssertEqual(document.state, .idle)
    }

    @MainActor
    func testCopyDisplayedUsesTheWrittenBackText() {
        var document = OCRResultModel("Original")
        document.writeBackTranslation("Translated")
        document.copyDisplayed()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "Translated")
        document.revertToOriginal()
        document.copyDisplayed()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "Original")
    }

    func testEmptyTranslationIsIgnored() {
        var document = OCRResultModel("Original")
        document.writeBackTranslation("   \n")
        XCTAssertFalse(document.isWrittenBack)
        XCTAssertEqual(document.displayed, "Original")
    }

    @MainActor
    func testUploadHistoryCapsAndPersists() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "MacToolTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = directory.appending(path: "upload-history.json")

        let history = UploadHistory(store: store)
        for index in 0..<(UploadHistory.limit + 5) {
            history.append(UploadRecord(url: "https://example.test/\(index).png", fileName: "shot-\(index).png",
                                        provider: ScreenshotUpload.s3.rawValue, byteCount: index))
        }
        XCTAssertEqual(history.records.count, UploadHistory.limit)
        XCTAssertEqual(history.records.first?.fileName, "shot-\(UploadHistory.limit + 4).png")
        XCTAssertEqual(history.records.last?.fileName, "shot-5.png")
        XCTAssertEqual(history.recent.count, UploadHistory.recentLimit)

        let reopened = UploadHistory(store: store)
        XCTAssertEqual(reopened.records, history.records)
        let attributes = try FileManager.default.attributesOfItem(atPath: store.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let removed = history.records[0].id
        history.remove(removed)
        XCTAssertFalse(UploadHistory(store: store).records.contains { $0.id == removed })

        history.clear()
        XCTAssertTrue(UploadHistory(store: store).records.isEmpty)
    }

    @MainActor
    func testUploadHistoryRecoversFromCorruptFile() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "MacToolTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = directory.appending(path: "upload-history.json")
        try Data("not json".utf8).write(to: store)

        let history = UploadHistory(store: store)
        XCTAssertTrue(history.records.isEmpty)
        XCTAssertNotNil(history.lastError)
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertTrue(files.contains { $0.hasPrefix("upload-history.corrupt-") }, "Corrupt file must be kept aside")
    }
}
