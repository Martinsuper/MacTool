import AppKit
@testable import NativeFeatureRuntime
import XCTest

@MainActor
final class QuickPhraseTests: XCTestCase {
    func testExactNormalizedMatchKeepsAllCandidatesInOrder() {
        let phrase = ClipPhrase(id: "one", trigger: " duanluyao ", values: ["alpha", "beta"])
        let matches = ClipPhraseCandidate.matching([phrase], query: " DUANLUYAO \n")
        XCTAssertEqual(matches.map(\.value), ["alpha", "beta"])
        XCTAssertEqual(Set(matches.map(\.id)).count, 2)
        for query in ["duan", "yao", "", " ", "unrelated"] {
            XCTAssertTrue(ClipPhraseCandidate.matching([phrase], query: query).isEmpty)
        }
    }

    func testPersistenceEditAndDeleteDoNotChangeClipboardHistory() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let library = try ClipboardLibrary(persistent: true, directory: root)
            try library.savePhrase(ClipPhrase(id: "one", trigger: " AbC ", values: ["alpha", " ", " beta "]))
        }
        let reopened = try ClipboardLibrary(persistent: true, directory: root)
        XCTAssertEqual(try reopened.phrases(), [ClipPhrase(id: "one", trigger: "AbC", values: ["alpha", " beta "])])
        try reopened.savePhrase(ClipPhrase(id: "one", trigger: "new", values: ["edited"]))
        XCTAssertTrue(ClipPhraseCandidate.matching(try reopened.phrases(), query: "abc").isEmpty)
        XCTAssertEqual(ClipPhraseCandidate.matching(try reopened.phrases(), query: "NEW").map(\.value), ["edited"])
        try reopened.deletePhrase("one")
        XCTAssertTrue(try reopened.phrases().isEmpty)
        XCTAssertTrue(try reopened.entries().isEmpty)
    }

    func testDuplicatesAndInvalidEditsAreRejectedAtomically() throws {
        let library = try ClipboardLibrary(persistent: false)
        let original = ClipPhrase(id: "one", trigger: "abc", values: ["keep"])
        let other = ClipPhrase(id: "two", trigger: "def", values: ["also keep"])
        try library.savePhrase(original)
        try library.savePhrase(other)
        for invalid in [
            ClipPhrase(id: "new", trigger: " ABC \n", values: ["duplicate"]),
            ClipPhrase(id: "two", trigger: "ABC", values: ["collision"]),
            ClipPhrase(id: "one", trigger: " ", values: ["empty trigger"]),
            ClipPhrase(id: "one", trigger: "abc", values: [" ", "\n"])
        ] {
            XCTAssertThrowsError(try library.savePhrase(invalid))
            XCTAssertEqual(try library.phrases(), [original, other])
        }
    }

    func testPhraseCopyDoesNotRecordItselfAndOrdinarySearchDoesNotInferPinyin() throws {
        let controller = ClipboardController()
        controller.library = try ClipboardLibrary(persistent: false)
        let pasteboard = NSPasteboard.general
        let snapshot = pasteboard.pasteboardItems?.map { item in
            item.types.reduce(into: [NSPasteboard.PasteboardType: Data]()) { $0[$1] = item.data(forType: $1) }
        } ?? []
        defer {
            pasteboard.clearContents()
            let items = snapshot.map { formats in
                let item = NSPasteboardItem()
                for (type, data) in formats { item.setData(data, forType: type) }
                return item
            }
            if !items.isEmpty { pasteboard.writeObjects(items) }
        }
        controller.copyText("candidate", shouldPaste: false)
        XCTAssertEqual(pasteboard.string(forType: .string), "candidate")
        XCTAssertEqual(controller.lastPasteboardChange, pasteboard.changeCount)
        XCTAssertTrue(try XCTUnwrap(controller.library).entries().isEmpty)
        let library = try XCTUnwrap(controller.library)
        try library.record(title: "你好", source: "test", kind: .text,
                           formats: [["public.utf8-plain-text": Data("你好".utf8)]],
                           fingerprint: "hello", limit: 10, retentionDays: 0)
        XCTAssertTrue(try library.search("nihao").isEmpty)
        XCTAssertEqual(try library.search("你好").count, 1)
    }
}
