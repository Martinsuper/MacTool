//
// ClipboardDomainStorageTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T46 剪贴板领域与存储接口单元测试（docs/plugin-implementation-tasks.md
// T46）：
// - 新增/去重：同内容不同格式序仍去重，使用计数与最近使用刷新；
// - 容量治理：条目数与总字节双限按最近使用淘汰（并列按创建时间序），
//   淘汰计数在变更结果中可观测；单点超限拒绝；
// - 查询：文本子串（大小写不敏感、限文本格式）、格式种类过滤、
//   最近使用倒序确定性排序、空结果；
// - 短语：短语集 CRUD、触发词精确匹配多集合按序、重复触发词拒绝；
// - 持久化：内存 + 文件双后端重启往返、损坏诊断与不覆盖、
//   显式替换、写失败快照不变；
// - 归档：往返、整替语义、合并新增计数、篡改摘要/版本拒绝且现状不变；
// - 非法条目/短语与额度超限结构化拒绝；全部文件用例使用真实临时
//   目录，时间走注入 VirtualClock（严禁真实 Task.sleep），每用例
//   结尾资源计数归零。
//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 测试替身（T46 前缀，避免跨文件耦合）

/// T07 VirtualClock 到 OperationClock 的适配器（advance 驱动）。
private struct T46VirtualClockAdapter: OperationClock {
    let virtualClock: VirtualClock

    var nowMilliseconds: Int64 { virtualClock.currentMilliseconds }

    func scheduleDeadline(
        deadlineMilliseconds deadline: Int64,
        identifier: String,
        fire: @escaping @Sendable () -> Void
    ) -> any OperationDeadlineHandle {
        T46VirtualDeadlineHandle(timer: virtualClock.scheduleTimer(
            deadlineMilliseconds: deadline, identifier: identifier, callback: fire
        ))
    }
}

private struct T46VirtualDeadlineHandle: OperationDeadlineHandle {
    let timer: VirtualTimerHandle

    func cancel() {
        timer.cancel()
    }
}

/// 写失败哨兵：验证失败透传且快照不变、不包装。
private struct T46Sentinel: Error, Equatable {
    let marker: String
}

/// 可注入写失败的后端包装：失败时不触达内层后端。
private final class T46FailingBackend: ClipboardDomainBackend, @unchecked Sendable {
    let inner = InMemoryClipboardDomainBackend()

    private let lock = NSLock()
    private var shouldFailStorage = false

    var shouldFail: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return shouldFailStorage
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            shouldFailStorage = newValue
        }
    }

    func readClipboardDomainData() throws -> Data? {
        try inner.readClipboardDomainData()
    }

    func writeClipboardDomainData(_ data: Data) throws {
        if shouldFail {
            throw T46Sentinel(marker: "write-sentinel")
        }
        try inner.writeClipboardDomainData(data)
    }
}

final class ClipboardDomainStorageTests: XCTestCase {
    // MARK: - 夹具

    private func entryID(_ rawValue: String) throws -> ClipboardEntryID {
        try ClipboardEntryID(rawValue)
    }

    private func phraseSetID(_ rawValue: String) throws -> ClipboardPhraseSetID {
        try ClipboardPhraseSetID(rawValue)
    }

    private func makeLimits(
        maxFormatItemBytes: Int64 = 262_144,
        maxEntryBytes: Int64 = 1_048_576,
        maxEntryCount: Int = 500,
        maxTotalBytes: Int64 = 64 * 1024 * 1024
    ) throws -> ClipboardDomainLimits {
        try ClipboardDomainLimits(
            maxFormatItemBytes: maxFormatItemBytes,
            maxEntryBytes: maxEntryBytes,
            maxEntryCount: maxEntryCount,
            maxTotalBytes: maxTotalBytes
        )
    }

    private func makeMemoryStore(
        clock: VirtualClock,
        limits: ClipboardDomainLimits = ClipboardDomainLimits.defaults
    ) -> (store: ClipboardDomainStore, backend: InMemoryClipboardDomainBackend) {
        let backend = InMemoryClipboardDomainBackend()
        let store = ClipboardDomainStore(
            backend: backend,
            clock: T46VirtualClockAdapter(virtualClock: clock),
            limits: limits
        )
        return (store, backend)
    }

    private func htmlFormat(_ html: String) throws -> ClipboardFormatData {
        try ClipboardFormatData(
            uniformTypeIdentifier: "public.html",
            data: Data(html.utf8)
        )
    }

    private func pngFormat(_ bytes: [UInt8]) throws -> ClipboardFormatData {
        try ClipboardFormatData(
            uniformTypeIdentifier: "public.png",
            data: Data(bytes)
        )
    }

    /// 断言操作抛出指定 kind 的 `PluginError`。
    private func assertThrowsPluginError(
        kind expectedKind: PlatformErrorKind,
        _ operation: () async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await operation()
            XCTFail("预期抛出 PluginError(kind: \(expectedKind.rawValue))", file: file, line: line)
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, expectedKind, file: file, line: line)
        } catch {
            XCTFail("错误类型不符：\(error)", file: file, line: line)
        }
    }

    // MARK: - 记录与去重

    func testRecordDeduplicatesAcrossFormatOrderAndRefreshesUse() async throws {
        let clock = VirtualClock()
        let (store, _) = makeMemoryStore(clock: clock)
        let firstID = try entryID("entry-1")
        let secondID = try entryID("entry-2")
        let formats = [
            try ClipboardFormatData.plainText("Alpha"),
            try htmlFormat("<b>Alpha</b>")
        ]

        let created = try await store.record(formats: formats, entryID: firstID)
        XCTAssertTrue(created.isNewEntry)
        XCTAssertEqual(created.entry.id, firstID)
        XCTAssertEqual(created.entry.useCount, 1)
        XCTAssertEqual(created.entry.createdAtMilliseconds, 0)
        XCTAssertEqual(created.entry.lastUsedAtMilliseconds, 0)
        XCTAssertEqual(created.evictedEntryCount, 0)

        clock.advance(byMilliseconds: 500)
        let duplicate = try await store.record(
            formats: Array(formats.reversed()),
            entryID: secondID
        )
        XCTAssertFalse(duplicate.isNewEntry)
        XCTAssertEqual(duplicate.entry.id, firstID)
        XCTAssertEqual(duplicate.entry.useCount, 2)
        XCTAssertEqual(duplicate.entry.createdAtMilliseconds, 0)
        XCTAssertEqual(duplicate.entry.lastUsedAtMilliseconds, 500)

        let all = try await store.allEntries()
        XCTAssertEqual(all.map(\.id), [firstID])

        clock.advance(byMilliseconds: 250)
        let used = try await store.recordUse(entryID: firstID)
        XCTAssertEqual(used.useCount, 3)
        XCTAssertEqual(used.lastUsedAtMilliseconds, 750)
        let t46Awaited37 = try await store.entry(id: firstID)
        XCTAssertEqual(t46Awaited37, used)
    }

    func testEntryValidationRejectsIllegalAndOversizeStructures() async throws {
        let id = try entryID("entry-x")
        await assertThrowsPluginError(kind: .invalidState) {
            _ = try ClipboardEntry(
                id: id, createdAtMilliseconds: 0, lastUsedAtMilliseconds: 0, formats: []
            )
        }
        await assertThrowsPluginError(kind: .invalidState) {
            _ = try ClipboardEntry(
                id: id,
                createdAtMilliseconds: 0,
                lastUsedAtMilliseconds: 0,
                formats: [
                    try ClipboardFormatData.plainText("a"),
                    try ClipboardFormatData.plainText("b")
                ]
            )
        }
        await assertThrowsPluginError(kind: .invalidState) {
            _ = try ClipboardEntry(
                id: id,
                createdAtMilliseconds: 10,
                lastUsedAtMilliseconds: 0,
                formats: [try ClipboardFormatData.plainText("a")]
            )
        }
        await assertThrowsPluginError(kind: .invalidState) {
            _ = try ClipboardFormatData(uniformTypeIdentifier: "bad type", data: Data("x".utf8))
        }
        await assertThrowsPluginError(kind: .invalidState) {
            _ = try ClipboardFormatData(
                uniformTypeIdentifier: ClipboardFormatData.plainTextUniformTypeIdentifier,
                data: Data()
            )
        }
        let perItemLimits = try makeLimits(maxFormatItemBytes: 4, maxEntryBytes: 100)
        await assertThrowsPluginError(kind: .quotaExceeded) {
            _ = try ClipboardEntry(
                id: id,
                createdAtMilliseconds: 0,
                lastUsedAtMilliseconds: 0,
                formats: [try ClipboardFormatData.plainText("12345")],
                limits: perItemLimits
            )
        }
        let totalLimits = try makeLimits(maxFormatItemBytes: 100, maxEntryBytes: 5)
        await assertThrowsPluginError(kind: .quotaExceeded) {
            _ = try ClipboardEntry(
                id: id,
                createdAtMilliseconds: 0,
                lastUsedAtMilliseconds: 0,
                formats: [
                    try ClipboardFormatData.plainText("abcd"),
                    try htmlFormat("ef")
                ],
                limits: totalLimits
            )
        }
        await assertThrowsPluginError(kind: .invalidState) {
            _ = try makeLimits(maxFormatItemBytes: 0)
        }
        await assertThrowsPluginError(kind: .invalidState) {
            _ = try makeLimits(maxEntryCount: 0)
        }
    }

    func testRecordRejectsEntryExceedingStoreTotalCapacity() async throws {
        let clock = VirtualClock()
        let (store, _) = makeMemoryStore(
            clock: clock,
            limits: try makeLimits(maxTotalBytes: 4)
        )
        await assertThrowsPluginError(kind: .quotaExceeded) {
            _ = try await store.record(
                formats: [try ClipboardFormatData.plainText("12345")],
                entryID: try self.entryID("too-big")
            )
        }
        let t46Awaited36 = try await store.allEntries()
        XCTAssertEqual(t46Awaited36, [])
    }

    func testRecordRejectsConflictingEntryID() async throws {
        let clock = VirtualClock()
        let (store, _) = makeMemoryStore(clock: clock)
        let id = try entryID("entry-1")
        _ = try await store.record(
            formats: [try ClipboardFormatData.plainText("one")],
            entryID: id
        )
        await assertThrowsPluginError(kind: .invalidState) {
            _ = try await store.record(
                formats: [try ClipboardFormatData.plainText("two")],
                entryID: id
            )
        }
        let t46Awaited35 = try await store.allEntries().map(\.id)
        XCTAssertEqual(t46Awaited35, [id])
    }

    // MARK: - 容量治理

    func testEvictionByEntryCountUsesLeastRecentlyUsed() async throws {
        let clock = VirtualClock()
        let (store, _) = makeMemoryStore(
            clock: clock,
            limits: try makeLimits(maxEntryCount: 2)
        )
        let idA = try entryID("a")
        let idB = try entryID("b")
        let idC = try entryID("c")
        _ = try await store.record(
            formats: [try ClipboardFormatData.plainText("A")], entryID: idA
        )
        clock.advance(byMilliseconds: 100)
        _ = try await store.record(
            formats: [try ClipboardFormatData.plainText("B")], entryID: idB
        )
        clock.advance(byMilliseconds: 100)
        _ = try await store.recordUse(entryID: idA)
        clock.advance(byMilliseconds: 100)
        let created = try await store.record(
            formats: [try ClipboardFormatData.plainText("C")], entryID: idC
        )
        XCTAssertTrue(created.isNewEntry)
        XCTAssertEqual(created.evictedEntryIDs, [idB])
        XCTAssertEqual(created.evictedEntryCount, 1)
        let t46Awaited34 = try await store.allEntries().map(\.id)
        XCTAssertEqual(t46Awaited34, [idC, idA])
    }

    func testEvictionTieBreaksByCreationOrder() async throws {
        let clock = VirtualClock()
        let (store, _) = makeMemoryStore(
            clock: clock,
            limits: try makeLimits(maxEntryCount: 2)
        )
        let idA = try entryID("a")
        let idB = try entryID("b")
        let idC = try entryID("c")
        _ = try await store.record(
            formats: [try ClipboardFormatData.plainText("A")], entryID: idA
        )
        clock.advance(byMilliseconds: 100)
        _ = try await store.record(
            formats: [try ClipboardFormatData.plainText("B")], entryID: idB
        )
        clock.advance(byMilliseconds: 100)
        // 两条目最近使用同为 200：并列时创建时间早者（A）先淘汰。
        _ = try await store.recordUse(entryID: idA)
        _ = try await store.recordUse(entryID: idB)
        clock.advance(byMilliseconds: 100)
        let created = try await store.record(
            formats: [try ClipboardFormatData.plainText("C")], entryID: idC
        )
        XCTAssertEqual(created.evictedEntryIDs, [idA])
        let t46Awaited33 = try await store.allEntries().map(\.id)
        XCTAssertEqual(t46Awaited33, [idC, idB])
    }

    func testEvictionByTotalBytes() async throws {
        let clock = VirtualClock()
        let (store, _) = makeMemoryStore(
            clock: clock,
            limits: try makeLimits(
                maxFormatItemBytes: 100,
                maxEntryBytes: 100,
                maxTotalBytes: 10
            )
        )
        let idA = try entryID("a")
        let idB = try entryID("b")
        let idC = try entryID("c")
        _ = try await store.record(
            formats: [try ClipboardFormatData.plainText("12345")], entryID: idA
        )
        clock.advance(byMilliseconds: 100)
        _ = try await store.record(
            formats: [try ClipboardFormatData.plainText("67890")], entryID: idB
        )
        clock.advance(byMilliseconds: 100)
        let created = try await store.record(
            formats: [try ClipboardFormatData.plainText("abc")], entryID: idC
        )
        XCTAssertEqual(created.evictedEntryIDs, [idA])
        XCTAssertEqual(created.evictedEntryCount, 1)
        let stats = try await store.statistics()
        XCTAssertEqual(stats.entryCount, 2)
        XCTAssertEqual(stats.totalByteCount, 8)
    }

    // MARK: - 查询

    func testSearchIsCaseInsensitiveTextOnlyAndEmptyResults() async throws {
        let clock = VirtualClock()
        let (store, _) = makeMemoryStore(clock: clock)
        let idText = try entryID("text")
        let idHTML = try entryID("html")
        _ = try await store.record(
            formats: [
                try ClipboardFormatData.plainText("Hello Clipboard"),
                try htmlFormat("<p>Other</p>")
            ],
            entryID: idText
        )
        _ = try await store.record(
            formats: [try htmlFormat("<p>Hello in markup only</p>")],
            entryID: idHTML
        )

        let t46Awaited32 = try await store.search(text: "hello").map(\.id)
        XCTAssertEqual(t46Awaited32, [idText])
        let t46Awaited31 = try await store.search(text: "CLIPBOARD").map(\.id)
        XCTAssertEqual(t46Awaited31, [idText])
        let t46Awaited30 = try await store.search(text: "missing")
        XCTAssertEqual(t46Awaited30, [])
        let t46Awaited29 = try await store.search(text: "   ")
        XCTAssertEqual(t46Awaited29, [])
        let t46Awaited28 = try await store.search(text: "")
        XCTAssertEqual(t46Awaited28, [])
    }

    func testFormatFilterCombinedQueryAndRecentOrdering() async throws {
        let clock = VirtualClock()
        let (store, _) = makeMemoryStore(clock: clock)
        let idA = try entryID("a")
        let idB = try entryID("b")
        let idC = try entryID("c")
        _ = try await store.record(
            formats: [try ClipboardFormatData.plainText("Alpha note")], entryID: idA
        )
        clock.advance(byMilliseconds: 100)
        _ = try await store.record(
            formats: [try pngFormat([1, 2, 3])], entryID: idB
        )
        clock.advance(byMilliseconds: 100)
        _ = try await store.record(
            formats: [
                try ClipboardFormatData.plainText("Alpha image"),
                try pngFormat([9, 9])
            ],
            entryID: idC
        )

        let t46Awaited27 = try await store.allEntries().map(\.id)
        XCTAssertEqual(t46Awaited27, [idC, idB, idA])
        let pngEntries = try await store.entries(containingAnyFormat: ["public.png"])
        XCTAssertEqual(pngEntries.map(\.id), [idC, idB])
        let queriedEntries = try await store.query(text: "alpha", formatIdentifiers: ["public.png"])
        XCTAssertEqual(queriedEntries.map(\.id), [idC])
        let t46Awaited26 = try await store.entries(containingAnyFormat: [])
        XCTAssertEqual(t46Awaited26, [])
        let nopeEntries = try await store.entries(containingAnyFormat: ["public.nope"])
        XCTAssertEqual(nopeEntries, [])

        clock.advance(byMilliseconds: 100)
        _ = try await store.recordUse(entryID: idA)
        let t46Awaited25 = try await store.allEntries().map(\.id)
        XCTAssertEqual(t46Awaited25, [idA, idC, idB])
    }

    // MARK: - 短语

    func testPhraseValidation() async throws {
        await assertThrowsPluginError(kind: .invalidState) {
            _ = try ClipboardPhrase(trigger: "   ", values: ["x"])
        }
        await assertThrowsPluginError(kind: .invalidState) {
            _ = try ClipboardPhrase(trigger: "hi", values: [])
        }
        await assertThrowsPluginError(kind: .invalidState) {
            _ = try ClipboardPhrase(trigger: "hi", values: [""])
        }
        let setID = try phraseSetID("set-1")
        await assertThrowsPluginError(kind: .invalidState) {
            _ = try ClipboardPhraseSet(
                id: setID,
                name: "  ",
                phrases: []
            )
        }
        await assertThrowsPluginError(kind: .invalidState) {
            _ = try ClipboardPhraseSet(
                id: setID,
                name: "默认",
                phrases: [
                    try ClipboardPhrase(trigger: "Hello", values: ["你好"]),
                    try ClipboardPhrase(trigger: " hello ", values: ["嘿"])
                ]
            )
        }
        let phrase = try ClipboardPhrase(trigger: "  hello  ", values: ["你好"])
        XCTAssertEqual(phrase.trigger, "hello")
    }

    func testPhraseSetCRUDAndTriggerMatchingInOrder() async throws {
        let clock = VirtualClock()
        let (store, _) = makeMemoryStore(clock: clock)
        let idFirst = try phraseSetID("set-1")
        let idSecond = try phraseSetID("set-2")
        let firstSet = try ClipboardPhraseSet(
            id: idFirst,
            name: "常用",
            phrases: [
                try ClipboardPhrase(trigger: "hello", values: ["你好", "您好"]),
                try ClipboardPhrase(trigger: "bye", values: ["再见"])
            ]
        )
        let secondSet = try ClipboardPhraseSet(
            id: idSecond,
            name: "备用",
            phrases: [try ClipboardPhrase(trigger: "Hello", values: ["嘿"])]
        )
        _ = try await store.savePhraseSet(firstSet)
        _ = try await store.savePhraseSet(secondSet)
        let t46Awaited24 = try await store.allPhraseSets()
        XCTAssertEqual(t46Awaited24, [firstSet, secondSet])
        let t46Awaited23 = try await store.phraseSet(id: idFirst)
        XCTAssertEqual(t46Awaited23, firstSet)

        let matches = try await store.phraseMatches(trigger: " HELLO ")
        XCTAssertEqual(matches.map(\.phraseSetID), [idFirst, idSecond])
        XCTAssertEqual(matches.first?.phrase.values, ["你好", "您好"])
        let t46Awaited22 = try await store.phraseMatches(trigger: "hell")
        XCTAssertEqual(t46Awaited22, [])
        let t46Awaited21 = try await store.phraseMatches(trigger: "  ")
        XCTAssertEqual(t46Awaited21, [])

        let updated = try await store.addPhrase(
            try ClipboardPhrase(trigger: "thanks", values: ["谢谢"]),
            toPhraseSet: idFirst
        )
        XCTAssertEqual(updated.phrases.count, 3)
        await assertThrowsPluginError(kind: .invalidState) {
            _ = try await store.addPhrase(
                try ClipboardPhrase(trigger: "Bye", values: ["拜"]),
                toPhraseSet: idFirst
            )
        }
        await assertThrowsPluginError(kind: .invalidState) {
            _ = try await store.addPhrase(
                try ClipboardPhrase(trigger: "new", values: ["新"]),
                toPhraseSet: try self.phraseSetID("missing-set")
            )
        }
        let removedPhraseUpper = try await store.removePhrase(trigger: "BYE", fromPhraseSet: idFirst)
        XCTAssertTrue(removedPhraseUpper)
        let removedPhraseLower = try await store.removePhrase(trigger: "bye", fromPhraseSet: idFirst)
        XCTAssertFalse(removedPhraseLower)
        let t46Awaited20 = try await store.phraseMatches(trigger: "bye")
        XCTAssertEqual(t46Awaited20, [])

        let renamed = try ClipboardPhraseSet(
            id: idFirst,
            name: "常用（已更新）",
            phrases: [try ClipboardPhrase(trigger: "hello", values: ["你好"])]
        )
        _ = try await store.savePhraseSet(renamed)
        let t46Awaited19 = try await store.phraseSet(id: idFirst)
        XCTAssertEqual(t46Awaited19, renamed)
        let allPhraseSetIDs = try await store.allPhraseSets().map(\.id)
        XCTAssertEqual(allPhraseSetIDs, [idFirst, idSecond])

        let t46Awaited18 = try await store.removePhraseSet(id: idSecond)
        XCTAssertTrue(t46Awaited18)
        let t46Awaited17 = try await store.removePhraseSet(id: idSecond)
        XCTAssertFalse(t46Awaited17)
        let helloMatches = try await store.phraseMatches(trigger: "hello")
        XCTAssertEqual(helloMatches.map(\.phraseSetID), [idFirst])
    }

    // MARK: - 持久化往返

    func testPersistenceRoundTripMemoryBackendRestart() async throws {
        let clock = VirtualClock()
        let backend = InMemoryClipboardDomainBackend()
        let adapter = T46VirtualClockAdapter(virtualClock: clock)
        let store = ClipboardDomainStore(backend: backend, clock: adapter)
        let idA = try entryID("a")
        _ = try await store.record(
            formats: [try ClipboardFormatData.plainText("persist te"), try pngFormat([1])],
            entryID: idA
        )
        clock.advance(byMilliseconds: 100)
        _ = try await store.recordUse(entryID: idA)
        let phraseSet = try ClipboardPhraseSet(
            id: try phraseSetID("set-1"),
            name: "常用",
            phrases: [try ClipboardPhrase(trigger: "hi", values: ["嗨"])]
        )
        _ = try await store.savePhraseSet(phraseSet)

        let reopened = ClipboardDomainStore(backend: backend, clock: adapter)
        let entries = try await reopened.allEntries()
        XCTAssertEqual(entries.map(\.id), [idA])
        XCTAssertEqual(entries.first?.useCount, 2)
        XCTAssertEqual(entries.first?.lastUsedAtMilliseconds, 100)
        let t46Awaited16 = try await reopened.allPhraseSets()
        XCTAssertEqual(t46Awaited16, [phraseSet])
        let t46Awaited14 = try await reopened.exportArchive()
        let t46Awaited15 = try await store.exportArchive()
        XCTAssertEqual(t46Awaited14, t46Awaited15)
    }

    func testPersistenceRoundTripFileBackendRestart() async throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer { storage.cleanup() }
        let clock = VirtualClock()
        let adapter = T46VirtualClockAdapter(virtualClock: clock)
        let store = ClipboardDomainStore(
            directory: storage.rootDirectoryURL,
            clock: adapter
        )
        let idA = try entryID("a")
        let idB = try entryID("b")
        _ = try await store.record(
            formats: [try ClipboardFormatData.plainText("first")], entryID: idA
        )
        clock.advance(byMilliseconds: 100)
        _ = try await store.record(
            formats: [try ClipboardFormatData.plainText("second"), try pngFormat([7])],
            entryID: idB
        )
        let expected = try await store.allEntries()

        let reopened = ClipboardDomainStore(
            directory: storage.rootDirectoryURL,
            clock: adapter
        )
        let t46Awaited13 = try await reopened.allEntries()
        XCTAssertEqual(t46Awaited13, expected)
        let stats = try await reopened.statistics()
        XCTAssertEqual(stats.entryCount, 2)
        XCTAssertEqual(
            stats.totalByteCount,
            expected.reduce(Int64(0)) { $0 + $1.totalByteCount }
        )

        storage.cleanup()
        assertNoLeaks(counter)
    }

    // MARK: - 损坏与写失败

    func testCorruptDataDiagnosticDoesNotEchoOrOverwriteUntilExplicitReplace() async throws {
        let clock = VirtualClock()
        let garbage = Data("SECRET-GARBAGE-XYZ".utf8)
        let backend = InMemoryClipboardDomainBackend(initialData: garbage)
        let store = ClipboardDomainStore(
            backend: backend,
            clock: T46VirtualClockAdapter(virtualClock: clock)
        )
        do {
            _ = try await store.load()
            XCTFail("预期损坏诊断")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
            XCTAssertFalse(error.message.contains("SECRET-GARBAGE-XYZ"))
            XCTAssertFalse("\(String(describing: error.details))".contains("SECRET"))
            XCTAssertEqual(
                error.details,
                .object([
                    "byteCount": .number(.int(Int64(garbage.count))),
                    "category": .string(
                        ClipboardDomainCorruptionCategory.undecodable.rawValue
                    ),
                    "expectedSchemaVersion": .number(.int(1))
                ])
            )
        }
        let diagnostic = await store.corruptionDiagnostic
        XCTAssertEqual(diagnostic?.category, .undecodable)
        XCTAssertEqual(diagnostic?.byteCount, garbage.count)

        await assertThrowsPluginError(kind: .invalidState) {
            _ = try await store.record(
                formats: [try ClipboardFormatData.plainText("new")]
            )
        }
        XCTAssertEqual(try backend.readClipboardDomainData(), garbage)

        let replaced = try await store.record(
            formats: [try ClipboardFormatData.plainText("new")],
            entryID: try entryID("fresh"),
            replacingCorrupt: true
        )
        XCTAssertTrue(replaced.isNewEntry)
        let t46Awaited12 = try await store.allEntries().map(\.id)
        XCTAssertEqual(t46Awaited12, [replaced.entry.id])
        let t46Awaited11 = await store.corruptionDiagnostic
        XCTAssertNil(t46Awaited11)
        XCTAssertNotEqual(try backend.readClipboardDomainData(), garbage)
    }

    func testCorruptInvalidShapeDiagnostic() async throws {
        let clock = VirtualClock()
        let malformed = Data(
            "{\"entries\":[],\"phraseSets\":[],\"schemaVersion\":1,\"extra\":1}".utf8
        )
        let backend = InMemoryClipboardDomainBackend(initialData: malformed)
        let store = ClipboardDomainStore(
            backend: backend,
            clock: T46VirtualClockAdapter(virtualClock: clock)
        )
        do {
            _ = try await store.load()
            XCTFail("预期形态非法诊断")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
            XCTAssertEqual(
                error.details?["category"],
                .string(ClipboardDomainCorruptionCategory.invalidShape.rawValue)
            )
        }
        XCTAssertEqual(try backend.readClipboardDomainData(), malformed)
    }

    func testCorruptFileBackendIsNotOverwritten() async throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer { storage.cleanup() }
        let backend = FileClipboardDomainBackend(directory: storage.rootDirectoryURL)
        let garbage = Data("file-garbage-bytes".utf8)
        try FileManager.default.createDirectory(
            at: storage.rootDirectoryURL,
            withIntermediateDirectories: true
        )
        try garbage.write(to: backend.fileURL, options: [.atomic])

        let clock = VirtualClock()
        let adapter = T46VirtualClockAdapter(virtualClock: clock)
        let store = ClipboardDomainStore(backend: backend, clock: adapter)
        await assertThrowsPluginError(kind: .invalidState) {
            _ = try await store.allEntries()
        }
        await assertThrowsPluginError(kind: .invalidState) {
            _ = try await store.record(
                formats: [try ClipboardFormatData.plainText("x")]
            )
        }
        XCTAssertEqual(try Data(contentsOf: backend.fileURL), garbage)

        _ = try await store.record(
            formats: [try ClipboardFormatData.plainText("x")],
            entryID: try entryID("fixed"),
            replacingCorrupt: true
        )
        let reopened = ClipboardDomainStore(backend: backend, clock: adapter)
        let t46Awaited10 = try await reopened.allEntries().count
        XCTAssertEqual(t46Awaited10, 1)

        storage.cleanup()
        assertNoLeaks(counter)
    }

    func testWriteFailureLeavesSnapshotUnchanged() async throws {
        let clock = VirtualClock()
        let backend = T46FailingBackend()
        let adapter = T46VirtualClockAdapter(virtualClock: clock)
        let store = ClipboardDomainStore(backend: backend, clock: adapter)
        let idA = try entryID("a")
        _ = try await store.record(
            formats: [try ClipboardFormatData.plainText("kept")], entryID: idA
        )

        backend.shouldFail = true
        do {
            _ = try await store.record(
                formats: [try ClipboardFormatData.plainText("new")],
                entryID: try entryID("b")
            )
            XCTFail("预期后端写入失败透传")
        } catch let error as T46Sentinel {
            XCTAssertEqual(error, T46Sentinel(marker: "write-sentinel"))
        }
        do {
            _ = try await store.savePhraseSet(
                try ClipboardPhraseSet(
                    id: try phraseSetID("set-1"),
                    name: "n",
                    phrases: []
                )
            )
            XCTFail("预期后端写入失败透传")
        } catch let error as T46Sentinel {
            XCTAssertEqual(error, T46Sentinel(marker: "write-sentinel"))
        }
        backend.shouldFail = false

        let t46Awaited9 = try await store.allEntries().map(\.id)
        XCTAssertEqual(t46Awaited9, [idA])
        let t46Awaited8 = try await store.allPhraseSets()
        XCTAssertEqual(t46Awaited8, [])
        let reopened = ClipboardDomainStore(backend: backend.inner, clock: adapter)
        let t46Awaited7 = try await reopened.allEntries().map(\.id)
        XCTAssertEqual(t46Awaited7, [idA])
    }

    // MARK: - 归档

    func testArchiveRoundTripAndReplaceSemantics() async throws {
        let sourceClock = VirtualClock()
        let (source, _) = makeMemoryStore(clock: sourceClock)
        let idA = try entryID("a")
        let idB = try entryID("b")
        _ = try await source.record(
            formats: [try ClipboardFormatData.plainText("Alpha")], entryID: idA
        )
        sourceClock.advance(byMilliseconds: 100)
        _ = try await source.record(
            formats: [try ClipboardFormatData.plainText("Beta"), try pngFormat([3])],
            entryID: idB
        )
        let phraseSet = try ClipboardPhraseSet(
            id: try phraseSetID("set-1"),
            name: "归档集",
            phrases: [try ClipboardPhrase(trigger: "hi", values: ["嗨"])]
        )
        _ = try await source.savePhraseSet(phraseSet)
        let expectedEntries = try await source.allEntries()
        let archive = try await source.exportArchive()

        let targetClock = VirtualClock()
        let (target, _) = makeMemoryStore(clock: targetClock)
        let result = try await target.importArchive(archive, mode: .replace)
        XCTAssertEqual(result.mode, .replace)
        XCTAssertEqual(result.addedEntryCount, 2)
        XCTAssertEqual(result.skippedDuplicateEntryCount, 0)
        XCTAssertEqual(result.evictedEntryCount, 0)
        XCTAssertEqual(result.entryCount, 2)
        XCTAssertEqual(result.phraseSetCount, 1)
        let t46Awaited6 = try await target.allEntries()
        XCTAssertEqual(t46Awaited6, expectedEntries)
        let t46Awaited5 = try await target.allPhraseSets()
        XCTAssertEqual(t46Awaited5, [phraseSet])

        // 整替语义：再次替换后额外记录消失。
        _ = try await target.record(
            formats: [try ClipboardFormatData.plainText("extra")],
            entryID: try entryID("extra")
        )
        _ = try await target.importArchive(archive, mode: .replace)
        let t46Awaited4 = try await target.allEntries()
        XCTAssertEqual(t46Awaited4, expectedEntries)
    }

    func testArchiveMergeCountsOnlyNewEntries() async throws {
        let sourceClock = VirtualClock()
        let (source, _) = makeMemoryStore(clock: sourceClock)
        _ = try await source.record(
            formats: [try ClipboardFormatData.plainText("shared")],
            entryID: try entryID("source-shared")
        )
        sourceClock.advance(byMilliseconds: 100)
        _ = try await source.record(
            formats: [try ClipboardFormatData.plainText("fresh")],
            entryID: try entryID("source-fresh")
        )
        let archive = try await source.exportArchive()

        let targetClock = VirtualClock()
        let (target, _) = makeMemoryStore(clock: targetClock)
        let localID = try entryID("local-shared")
        let local = try await target.record(
            formats: [try ClipboardFormatData.plainText("shared")],
            entryID: localID
        )
        let result = try await target.importArchive(archive, mode: .merge)
        XCTAssertEqual(result.mode, .merge)
        XCTAssertEqual(result.addedEntryCount, 1)
        XCTAssertEqual(result.skippedDuplicateEntryCount, 1)
        XCTAssertEqual(result.entryCount, 2)
        let entries = try await target.allEntries()
        XCTAssertTrue(entries.contains { $0.id == localID })
        let freshSourceID = try entryID("source-fresh")
        XCTAssertTrue(entries.contains { $0.id == freshSourceID })
        XCTAssertEqual(
            entries.first { $0.id == localID }?.createdAtMilliseconds,
            local.entry.createdAtMilliseconds
        )
    }

    func testArchiveTamperedPayloadDigestRejectedAndUnchanged() async throws {
        let sourceClock = VirtualClock()
        let (source, _) = makeMemoryStore(clock: sourceClock)
        _ = try await source.record(
            formats: [try ClipboardFormatData.plainText("Alpha")],
            entryID: try entryID("a")
        )
        let exported = try await source.exportArchive()
        let exportedText = String(decoding: exported, as: UTF8.self)
        // “Alpha” 的 Base64 为 QWxwaGE=；改动一字符保持可解码但摘要不符。
        let tamperedText = exportedText.replacingOccurrences(
            of: "QWxwaGE=", with: "QWxwaGJ="
        )
        XCTAssertNotEqual(tamperedText, exportedText)
        let tampered = Data(tamperedText.utf8)

        let targetClock = VirtualClock()
        let (target, _) = makeMemoryStore(clock: targetClock)
        let keepID = try entryID("keep")
        _ = try await target.record(
            formats: [try ClipboardFormatData.plainText("keep")], entryID: keepID
        )
        for mode in [ClipboardArchiveImportMode.replace, .merge] {
            do {
                _ = try await target.importArchive(tampered, mode: mode)
                XCTFail("预期摘要不符拒绝")
            } catch let error as PluginError {
                XCTAssertEqual(error.kind, .invalidState)
                XCTAssertEqual(
                    error.details?["category"],
                    .string(ClipboardDomainCorruptionCategory.digestMismatch.rawValue)
                )
            }
            let t46Awaited3 = try await target.allEntries().map(\.id)
            XCTAssertEqual(t46Awaited3, [keepID])
        }
    }

    func testArchiveUnsupportedVersionRejectedAndUnchanged() async throws {
        let sourceClock = VirtualClock()
        let (source, _) = makeMemoryStore(clock: sourceClock)
        _ = try await source.record(
            formats: [try ClipboardFormatData.plainText("Alpha")],
            entryID: try entryID("a")
        )
        let exportedText = String(
            decoding: try await source.exportArchive(), as: UTF8.self
        )
        let futureText = exportedText.replacingOccurrences(
            of: "\"schemaVersion\":1",
            with: "\"schemaVersion\":99"
        )
        XCTAssertTrue(futureText.contains("\"schemaVersion\":99"))

        let targetClock = VirtualClock()
        let (target, _) = makeMemoryStore(clock: targetClock)
        let keepID = try entryID("keep")
        _ = try await target.record(
            formats: [try ClipboardFormatData.plainText("keep")], entryID: keepID
        )
        do {
            _ = try await target.importArchive(Data(futureText.utf8), mode: .replace)
            XCTFail("预期版本不支持拒绝")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
            XCTAssertEqual(
                error.details?["category"],
                .string(
                    ClipboardDomainCorruptionCategory.unsupportedSchemaVersion.rawValue
                )
            )
        }
        let t46Awaited2 = try await target.allEntries().map(\.id)
        XCTAssertEqual(t46Awaited2, [keepID])
    }

    func testArchiveGarbageRejectedAndUnchanged() async throws {
        let clock = VirtualClock()
        let (store, _) = makeMemoryStore(clock: clock)
        let keepID = try entryID("keep")
        _ = try await store.record(
            formats: [try ClipboardFormatData.plainText("keep")], entryID: keepID
        )
        await assertThrowsPluginError(kind: .invalidState) {
            _ = try await store.importArchive(Data("not an archive".utf8), mode: .replace)
        }
        let t46Awaited1 = try await store.allEntries().map(\.id)
        XCTAssertEqual(t46Awaited1, [keepID])
    }
}
