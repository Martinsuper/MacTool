import Foundation
import XCTest
@testable import MacTool

final class ClipboardArchiveTests: XCTestCase {
    @MainActor
    func testExportImportRoundTripRestoresEverything() throws {
        let source = try ClipboardLibrary(persistent: false)
        let textPayload = Data("hello 剪贴板".utf8)
        try source.record(title: "第一条 文字记录", source: "com.test", kind: .text,
                          formats: [["public.utf8-plain-text": textPayload, "public.html": Data("<p>x</p>".utf8)]],
                          fingerprint: "one", limit: 100, retentionDays: 0)
        try source.record(title: "截图 图片记录", source: "com.test", kind: .image,
                          formats: [["public.png": Data(repeating: 0x7F, count: 2_048)]],
                          fingerprint: "two", limit: 100, retentionDays: 0)
        let pinned = try XCTUnwrap(try source.entries().first { $0.title == "第一条 文字记录" })
        try source.pin(pinned)
        try source.saveCollection(id: "collection-1", name: "工作")
        try source.toggleMembership(entry: pinned.id, collection: "collection-1")
        try source.savePhrase(ClipPhrase(id: "phrase-1", trigger: "签名", values: ["Martin", "M."]))

        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try source.writeArchive(to: url)
        XCTAssertGreaterThan(try Data(contentsOf: url).count, 0)

        let destination = try ClipboardLibrary(persistent: false)
        let archive = try ClipboardArchive.decode(try Data(contentsOf: url))
        let summary = try destination.importArchive(archive)
        XCTAssertEqual(summary, ClipboardImportSummary(entries: 2, collections: 1, phrases: 1))

        XCTAssertEqual(Set(try destination.entries().map(\.title)),
                       Set(try source.entries().map(\.title)))
        XCTAssertEqual(try destination.entries().filter(\.pinned).map(\.title), ["第一条 文字记录"])
        XCTAssertEqual(try destination.formats(id: pinned.id).first,
                       ["public.utf8-plain-text": textPayload, "public.html": Data("<p>x</p>".utf8)])
        XCTAssertEqual(try destination.collections(), [ClipCollection(id: "collection-1", name: "工作")])
        XCTAssertEqual(try destination.membership(), ["collection-1": [pinned.id]])
        XCTAssertEqual(try destination.phrases(), [ClipPhrase(id: "phrase-1", trigger: "签名", values: ["Martin", "M."])])

        // Re-importing the same archive must update in place, not duplicate.
        let again = try destination.importArchive(archive)
        XCTAssertEqual(again.entries, 2)
        XCTAssertEqual(try destination.entries().count, 2)
        XCTAssertEqual(try destination.phrases().count, 1)
        XCTAssertEqual(try destination.search("文字记录").count, 1, "Imported rows must be searchable")
    }

    @MainActor
    func testImportReplacesExistingEntryWithSameIdentifier() throws {
        let library = try ClipboardLibrary(persistent: false)
        try library.record(title: "旧标题", source: "com.test", kind: .text,
                           formats: [["public.utf8-plain-text": Data("old".utf8)]],
                           fingerprint: "fingerprint", limit: 100, retentionDays: 0)
        let entry = try XCTUnwrap(try library.entries().first)

        var archive = try library.makeArchive()
        archive.entries[0].title = "新标题"
        archive.entries[0].pinned = true
        archive.entries[0].formats = [["public.utf8-plain-text": Data("new".utf8)]]
        _ = try library.importArchive(archive)

        XCTAssertEqual(try library.entries().map(\.id), [entry.id])
        XCTAssertEqual(try library.entries().map(\.title), ["新标题"])
        XCTAssertTrue(try library.entries()[0].pinned)
        XCTAssertEqual(try library.formats(id: entry.id), [["public.utf8-plain-text": Data("new".utf8)]])
        XCTAssertEqual(try library.search("新标题").count, 1)
        XCTAssertEqual(try library.search("旧标题").count, 0)
    }

    @MainActor
    func testUnsupportedArchiveVersionIsRejected() throws {
        let library = try ClipboardLibrary(persistent: false)
        var archive = try library.makeArchive()
        archive.version = 99
        XCTAssertThrowsError(try library.importArchive(archive))
    }

    func testBackupScheduleTriggersOnlyWhenDue() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(ClipboardBackupSchedule.isDue(lastBackup: nil, now: now, intervalHours: 24))
        XCTAssertFalse(ClipboardBackupSchedule.isDue(lastBackup: now.addingTimeInterval(-3600), now: now, intervalHours: 24))
        XCTAssertTrue(ClipboardBackupSchedule.isDue(lastBackup: now.addingTimeInterval(-86_400), now: now, intervalHours: 24))
        XCTAssertFalse(ClipboardBackupSchedule.isDue(lastBackup: nil, now: now, intervalHours: 0))
    }

    func testBackupNamesSortAndExpireOldest() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let name = ClipboardBackupSchedule.fileName(for: date)
        XCTAssertTrue(name.hasPrefix("Auto-"))
        XCTAssertTrue(name.hasSuffix(".sqlite"))

        let names = ["Auto-20260101-000000.sqlite", "Auto-20260102-000000.sqlite",
                     "Auto-20260103-000000.sqlite", "Manual.sqlite", "Auto-20260102-000000.sqlite-wal"]
        XCTAssertEqual(ClipboardBackupSchedule.expiredBackups(names: names, keep: 2),
                       ["Auto-20260101-000000.sqlite"])
        XCTAssertEqual(ClipboardBackupSchedule.expiredBackups(names: names, keep: 5), [])
    }

    func testPastePlannerPreservesPanelOrderAndJoinsText() {
        let entries = [
            ClipEntry(id: "a", title: "A", source: "", date: .now, pinned: true, kind: .text),
            ClipEntry(id: "b", title: "B", source: "", date: .now, pinned: false, kind: .text),
            ClipEntry(id: "c", title: "C", source: "", date: .now, pinned: false, kind: .text)
        ]
        XCTAssertEqual(ClipboardPastePlanner.orderedSelection(["c", "a"], entries: entries).map(\.id), ["a", "c"])
        XCTAssertEqual(ClipboardPastePlanner.batchText(["  first  \n", "second", "\n"]), "  first  \nsecond")
        XCTAssertEqual(ClipboardPastePlanner.batchText(["a", "b"], separator: " | "), "a | b")
    }
}
