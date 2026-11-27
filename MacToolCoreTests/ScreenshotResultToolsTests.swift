import Foundation
import XCTest
@testable import MacTool

final class ScreenshotResultToolsTests: XCTestCase {
    func testSearchURLPercentEncodesQuery() throws {
        let url = try XCTUnwrap(ScreenshotSearchEngine.bing.url(for: "MacTool & 截图 +1"))
        XCTAssertEqual(url.absoluteString,
                       "https://www.bing.com/search?q=MacTool%20%26%20%E6%88%AA%E5%9B%BE%20%2B1")
        XCTAssertNil(ScreenshotSearchEngine.google.url(for: "   "))
        XCTAssertEqual(ScreenshotSearchEngine.baidu.url(for: "abc")?.host, "www.baidu.com")
        XCTAssertEqual(ScreenshotSearchEngine.google.url(for: "abc")?.absoluteString,
                       "https://www.google.com/search?q=abc")
    }

    func testTranslationWritesBackAndRestores() {
        var document = OCRResultText("Hello world")
        XCTAssertFalse(document.isWrittenBack)
        XCTAssertEqual(document.current, "Hello world")

        document.applyTranslation("你好，世界")
        XCTAssertTrue(document.isWrittenBack)
        XCTAssertTrue(document.hasTranslation)
        XCTAssertEqual(document.current, "你好，世界")
        XCTAssertEqual(document.original, "Hello world")

        document.restoreOriginal()
        XCTAssertFalse(document.isWrittenBack)
        XCTAssertEqual(document.current, "Hello world")
        XCTAssertEqual(document.translated, "你好，世界")

        document.clearTranslation()
        XCTAssertNil(document.translated)
        XCTAssertEqual(document.current, "Hello world")
    }

    func testEmptyTranslationIsIgnored() {
        var document = OCRResultText("Original")
        document.applyTranslation("   \n")
        XCTAssertFalse(document.isWrittenBack)
        XCTAssertEqual(document.current, "Original")
    }

    func testUploadHistoryKeepsNewestRecordsWithinLimit() {
        var history = UploadHistory()
        for index in 0..<(UploadHistory.limit + 5) {
            history.add(UploadRecord(provider: .s3, name: "shot-\(index).png", address: "", bytes: index))
        }
        XCTAssertEqual(history.records.count, UploadHistory.limit)
        XCTAssertEqual(history.records.first?.name, "shot-\(UploadHistory.limit + 4).png")
        XCTAssertEqual(history.records.last?.name, "shot-5.png")

        let removed = history.records[0].id
        history.remove(removed)
        XCTAssertEqual(history.records.count, UploadHistory.limit - 1)
        XCTAssertFalse(history.records.contains { $0.id == removed })

        history.removeAll()
        XCTAssertTrue(history.records.isEmpty)
    }

    func testUploadHistoryRoundTripsThroughJSON() throws {
        var history = UploadHistory()
        history.add(UploadRecord(provider: .r2, name: "a.png", address: "https://example.test/a.png",
                                 bytes: 2048, succeeded: true, message: nil))
        history.add(UploadRecord(provider: .qiniu, name: "b.png", bytes: 0, succeeded: false, message: "offline"))
        let decoded = try JSONDecoder().decode(UploadHistory.self, from: JSONEncoder().encode(history))
        XCTAssertEqual(decoded, history)
    }

    @MainActor
    func testUploadHistoryStorePersistsRecords() throws {
        let suite = "MacToolTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = UploadHistoryStore(defaults: defaults)
        store.record(provider: .aliyun, name: "history.png", address: "https://example.test/history.png", bytes: 512)
        XCTAssertEqual(store.records.count, 1)
        XCTAssertTrue(store.records[0].succeeded)

        let reopened = UploadHistoryStore(defaults: defaults)
        XCTAssertEqual(reopened.records, store.records)

        reopened.remove(store.records[0].id)
        XCTAssertTrue(UploadHistoryStore(defaults: defaults).records.isEmpty)
    }
}
