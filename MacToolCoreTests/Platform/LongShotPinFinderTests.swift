//
// LongShotPinFinderTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T50 长截图拼接 / 钉图登记 / Finder 批量工具单元测试：
// - 拼接全表：重叠去重、间隙定位、不一致行段定位、单帧退化、
//   负偏移 / 零高 / 非单调 / 重复标识 / 溢出校验；
// - 钉图：登记序号与列表序、取消与序号不复用、双上限拒绝不驱逐、
//   快照往返全等、损坏数据拒绝且现状不变、超限恢复拒绝；
// - Finder：三动作全成功、部分失败独立汇总且不回显路径、
//   未知类别失败、取消中途剩余项不再触达缝隙、去重与空批次、
//   相对路径引用校验；
// - 全部经假动作缝隙与任务屏障驱动，无真实睡眠、无真实文件
//   移动/删除；取消用例以资源计数归零收尾。
//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import XCTest

// MARK: - 假 Finder 缝隙

/// 假文件动作：记录全部触达，可按相对路径注入结构化/通用失败，
/// 或在指定文件上挂起于任务屏障（取消时确定性抛错）。
private final class FinderFakeActions: LongShotFinderFileActions, @unchecked Sendable {
    private struct InjectedGenericError: Error {}

    private let lock = NSLock()
    private let barrier: TaskBarrier?
    private let gatedPath: String?
    private var callsStorage: [String] = []
    private var failures: [String: PluginError] = [:]
    private var genericFailurePaths = Set<String>()

    init(barrier: TaskBarrier? = nil, gatedPath: String? = nil) {
        self.barrier = barrier
        self.gatedPath = gatedPath
    }

    var calls: [String] {
        lock.lock()
        defer { lock.unlock() }
        return callsStorage
    }

    func fail(path: String, with error: PluginError) {
        lock.lock()
        failures[path] = error
        lock.unlock()
    }

    func failGenerically(path: String) {
        lock.lock()
        genericFailurePaths.insert(path)
        lock.unlock()
    }

    private func perform(
        file: LongShotFinderFileReference, action: String
    ) async throws {
        lock.lock()
        callsStorage.append("\(file.relativePath)|\(action)")
        lock.unlock()
        if let barrier, file.relativePath == gatedPath {
            try await barrier.arriveAndWait(at: "finder-in-flight")
        }
        if Task.isCancelled { throw CancellationError() }
        lock.lock()
        let injected = failures[file.relativePath]
        let isGeneric = genericFailurePaths.contains(file.relativePath)
        lock.unlock()
        if let injected { throw injected }
        if isGeneric { throw InjectedGenericError() }
    }

    func revealInFinder(file: LongShotFinderFileReference) async throws {
        try await perform(file: file, action: "revealInFinder")
    }

    func moveToTrash(file: LongShotFinderFileReference) async throws {
        try await perform(file: file, action: "moveToTrash")
    }

    func copyToDirectory(
        file: LongShotFinderFileReference,
        destination: LongShotFinderCopyDestination
    ) async throws {
        try await perform(
            file: file, action: "copyToDirectory:\(destination.relativeDirectory)")
    }
}

// MARK: - 测试主体

final class LongShotPinFinderTests: XCTestCase {
    // MARK: 辅助

    private func rows(_ prefix: String, _ range: ClosedRange<Int>) -> [String] {
        range.map { "\(prefix)\($0)" }
    }

    private func stitchFrame(
        _ id: String, offset: Int, digests: [String]
    ) throws -> LongShotFrameRowDescriptor {
        LongShotFrameRowDescriptor(
            frameID: try LongShotPinFrameID(id),
            verticalOffset: offset,
            rowDigests: digests)
    }

    /// 断言拼接被结构化拒绝并返回错误（成功则测试失败）。
    private func stitchRejection(
        _ frames: [LongShotFrameRowDescriptor],
        file: StaticString = #filePath, line: UInt = #line
    ) -> PluginError {
        do {
            _ = try LongShotStitchPlanner.plan(frames: frames)
            XCTFail("预期拼接被拒绝，规划却成功", file: file, line: line)
            return PluginError.invalidState("unreachable")
        } catch let error as PluginError {
            return error
        } catch {
            XCTFail("预期 PluginError，实际 \(error)", file: file, line: line)
            return PluginError.invalidState("unreachable")
        }
    }

    private func detailValue(_ error: PluginError, _ key: String) -> String? {
        guard case .object(let fields) = error.details else { return nil }
        switch fields[key] {
        case .string(let value): return value
        case .number(.int(let value)): return String(value)
        default: return nil
        }
    }

    private func assertStitchRejected(
        _ frames: [LongShotFrameRowDescriptor],
        reason expectedReason: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let error = stitchRejection(frames, file: file, line: line)
        XCTAssertEqual(error.kind, .invalidState, "\(error)", file: file, line: line)
        XCTAssertEqual(
            detailValue(error, "reason"), expectedReason,
            "拒绝原因应为 \(expectedReason)，实际 details: \(String(describing: error.details))",
            file: file, line: line)
    }

    /// 断言同步操作抛出指定类别的 PluginError。
    private func assertThrowsPluginError(
        kind expectedKind: PlatformErrorKind,
        _ operation: () throws -> Void,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        do {
            try operation()
            XCTFail("预期抛出 \(expectedKind.rawValue)，操作却成功", file: file, line: line)
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, expectedKind, "\(error)", file: file, line: line)
        } catch {
            XCTFail("预期 PluginError(\(expectedKind.rawValue))，实际 \(error)",
                    file: file, line: line)
        }
    }

    /// 断言异步操作抛出指定类别的 PluginError。
    private func assertAsyncPluginError<T>(
        kind expectedKind: PlatformErrorKind,
        _ operation: () async throws -> T,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await operation()
            XCTFail("预期抛出 \(expectedKind.rawValue)，操作却成功", file: file, line: line)
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, expectedKind, "\(error)", file: file, line: line)
        } catch {
            XCTFail("预期 PluginError(\(expectedKind.rawValue))，实际 \(error)",
                    file: file, line: line)
        }
    }

    private func pinPoint(x: Double = 10, y: Double = 20) throws -> LongShotPinPoint {
        try LongShotPinPoint(x: x, y: y)
    }

    private func finderItem(
        _ path: String, _ action: LongShotFinderAction
    ) throws -> LongShotFinderBatchItem {
        LongShotFinderBatchItem(
            file: try LongShotFinderFileReference(path), action: action)
    }

    // MARK: 长截图拼接

    func testStitchAdjacentNoOverlapSegments() throws {
        let plan = try LongShotStitchPlanner.plan(frames: [
            try stitchFrame("f1", offset: 0, digests: rows("r", 0...1)),
            try stitchFrame("f2", offset: 2, digests: rows("r", 2...2)),
            try stitchFrame("f3", offset: 3, digests: rows("r", 3...4))
        ])
        XCTAssertEqual(plan.totalHeight, 5)
        XCTAssertEqual(plan.frameCount, 3)
        XCTAssertEqual(plan.segmentCount, 3)
        XCTAssertEqual(plan.sourceFrameIDs.map(\.rawValue), ["f1", "f2", "f3"])
        XCTAssertEqual(plan.segments.map(\.sourceFrameID.rawValue), ["f1", "f2", "f3"])
        XCTAssertEqual(plan.segments.map(\.rowCount), [2, 1, 2])
        XCTAssertEqual(plan.segments.map(\.targetStartRow), [0, 2, 3])
        XCTAssertEqual(plan.segments.map(\.targetEndRowExclusive), [2, 3, 5])
        XCTAssertEqual(plan.segments.map(\.sourceStartRow), [0, 0, 0])
        XCTAssertEqual(plan.segments.map(\.sourceEndRowExclusive), [2, 1, 2])
    }

    func testStitchOverlapDeduplicatesAndFullyCoveredFrame() throws {
        // f2 与 f1 重叠第 2 行（摘要一致）只贡献第 3 行；
        // f3 全程落在既有覆盖内（偏移更深、行更少）不产生新段。
        let plan = try LongShotStitchPlanner.plan(frames: [
            try stitchFrame("f1", offset: 0, digests: rows("r", 0...2)),
            try stitchFrame("f2", offset: 2, digests: rows("r", 2...3)),
            try stitchFrame("f3", offset: 3, digests: rows("r", 3...3))
        ])
        XCTAssertEqual(plan.totalHeight, 4)
        XCTAssertEqual(plan.frameCount, 3)
        XCTAssertEqual(plan.segmentCount, 2, "完全重叠帧不产生输出段")
        XCTAssertEqual(plan.sourceFrameIDs.map(\.rawValue), ["f1", "f2", "f3"],
                       "源帧清单仍含不产段帧（供编辑器映射）")
        let second = plan.segments[1]
        XCTAssertEqual(second.sourceFrameID.rawValue, "f2")
        XCTAssertEqual(second.sourceStartRow, 1)
        XCTAssertEqual(second.sourceEndRowExclusive, 2)
        XCTAssertEqual(second.targetStartRow, 3)
        XCTAssertEqual(second.rowCount, 1)
    }

    func testStitchSingleFrame() throws {
        let plan = try LongShotStitchPlanner.plan(frames: [
            try stitchFrame("only", offset: 0, digests: rows("r", 0...2))
        ])
        XCTAssertEqual(plan.totalHeight, 3)
        XCTAssertEqual(plan.segmentCount, 1)
        XCTAssertEqual(plan.segments.first?.sourceFrameID.rawValue, "only")
    }

    func testStitchGapRejectedLocatesMissingRows() throws {
        // 中间间隙：f1 覆盖 [0,2)，f2 自第 4 行起，缺 [2,4)。
        let middleGap = stitchRejection([
            try stitchFrame("f1", offset: 0, digests: rows("r", 0...1)),
            try stitchFrame("f2", offset: 4, digests: rows("r", 4...4))
        ])
        XCTAssertEqual(detailValue(middleGap, "reason"), "gap")
        XCTAssertEqual(detailValue(middleGap, "missingStartRow"), "2")
        XCTAssertEqual(detailValue(middleGap, "missingEndRowExclusive"), "4")
        XCTAssertEqual(detailValue(middleGap, "frameID"), "f2")

        // 首帧偏移非零即行首间隙：缺 [0,3)。
        let leadingGap = stitchRejection([
            try stitchFrame("f1", offset: 3, digests: rows("r", 3...3))
        ])
        XCTAssertEqual(detailValue(leadingGap, "reason"), "gap")
        XCTAssertEqual(detailValue(leadingGap, "missingStartRow"), "0")
        XCTAssertEqual(detailValue(leadingGap, "missingEndRowExclusive"), "3")
    }

    func testStitchOverlapMismatchLocatesRun() throws {
        // f2 第 2、3 行与 f1 既有覆盖不一致（连续两行），
        // 拒绝行段定位为目标行 [2,4)，新行第 4 行不掩盖缺陷。
        let error = stitchRejection([
            try stitchFrame("f1", offset: 0, digests: ["r0", "r1", "bad-a", "bad-b"]),
            try stitchFrame("f2", offset: 2, digests: ["x2", "x3", "r4"])
        ])
        XCTAssertEqual(error.kind, .invalidState)
        XCTAssertEqual(detailValue(error, "reason"), "overlapMismatch")
        XCTAssertEqual(detailValue(error, "targetStartRow"), "2")
        XCTAssertEqual(detailValue(error, "targetEndRowExclusive"), "4")
        XCTAssertEqual(detailValue(error, "sourceStartRow"), "0")
        XCTAssertEqual(detailValue(error, "sourceEndRowExclusive"), "2")
        XCTAssertEqual(detailValue(error, "frameID"), "f2")
        XCTAssertEqual(detailValue(error, "existingFrameID"), "f1")
        // 诊断不回显逐行摘要正文。
        XCTAssertFalse(String(describing: error.details).contains("bad-a"))
        XCTAssertFalse(String(describing: error.details).contains("x2"))
    }

    func testStitchInvalidFramesRejected() throws {
        assertStitchRejected([], reason: "emptyFrames")

        assertStitchRejected(
            [try stitchFrame("f1", offset: -1, digests: ["r0"])],
            reason: "negativeOffset")

        assertStitchRejected(
            [try stitchFrame("f1", offset: 0, digests: [])],
            reason: "zeroHeight")

        let emptyDigest = stitchRejection([
            try stitchFrame("f1", offset: 0, digests: ["r0", ""])
        ])
        XCTAssertEqual(detailValue(emptyDigest, "reason"), "emptyRowDigest")
        XCTAssertEqual(detailValue(emptyDigest, "rowIndex"), "1")

        assertStitchRejected(
            [
                try stitchFrame("dup", offset: 0, digests: ["r0"]),
                try stitchFrame("dup", offset: 1, digests: ["r1"])
            ],
            reason: "duplicateFrameID")

        // 偏移相等不满足严格单调。
        assertStitchRejected(
            [
                try stitchFrame("f1", offset: 0, digests: ["r0", "r1"]),
                try stitchFrame("f2", offset: 0, digests: ["r0"])
            ],
            reason: "nonMonotonicOffset")

        // 偏移倒退同样拒绝（规划器不排序纠正）。
        assertStitchRejected(
            [
                try stitchFrame("f1", offset: 2, digests: ["r2"]),
                try stitchFrame("f2", offset: 1, digests: ["r1"])
            ],
            reason: "nonMonotonicOffset")

        assertStitchRejected(
            [try stitchFrame("f1", offset: Int.max, digests: ["r0"])],
            reason: "offsetOverflow")
    }

    // MARK: 钉图登记

    func testPinRegisterListOrderUnpinAndSequenceNotReused() async throws {
        let counter = ResourceCounter()
        counter.acquire(.task, identifier: "pin-order-test")
        let registry = LongShotPinRegistry()

        let first = try await registry.pin(
            id: try LongShotPinEntryID("pin-a"),
            resourceID: try ResourceID("res-a"),
            byteCount: 100, position: try pinPoint(x: 1, y: 2), scale: 1.5)
        let second = try await registry.pin(
            id: try LongShotPinEntryID("pin-b"),
            resourceID: try ResourceID("res-b"),
            byteCount: 200, position: try pinPoint(x: 3, y: 4), scale: 0.5)
        XCTAssertEqual(first.pinnedSequence, 1)
        XCTAssertEqual(second.pinnedSequence, 2)
        let t50Awaited22 = await registry.entryCount
        XCTAssertEqual(t50Awaited22, 2)
        let t50Awaited21 = await registry.totalByteCount
        XCTAssertEqual(t50Awaited21, 300)
        let entryA = await registry.entry(id: try LongShotPinEntryID("pin-a"))
        XCTAssertEqual(entryA, first)
        let t50Awaited20 = await registry.entry(id: try LongShotPinEntryID("pin-missing"))
        XCTAssertNil(t50Awaited20)

        // 列表按钉住时序（序号升序）。
        let listAB = await registry.list()
        XCTAssertEqual(listAB.map(\.id.rawValue), ["pin-a", "pin-b"])

        // 取消生效后同名再钉序号不复用（单调至 3），且排在末尾。
        let t50Awaited19 = await registry.unpin(id: try LongShotPinEntryID("pin-a"))
        XCTAssertTrue(t50Awaited19)
        let t50Awaited18 = await registry.unpin(id: try LongShotPinEntryID("pin-a"))
        XCTAssertFalse(t50Awaited18)
        let t50Awaited17 = await registry.totalByteCount
        XCTAssertEqual(t50Awaited17, 200)
        let third = try await registry.pin(
            id: try LongShotPinEntryID("pin-a"),
            resourceID: try ResourceID("res-a2"),
            byteCount: 50, position: try pinPoint(), scale: 1)
        XCTAssertEqual(third.pinnedSequence, 3)
        let listBA = await registry.list()
        XCTAssertEqual(listBA.map(\.id.rawValue), ["pin-b", "pin-a"])
        let t50Awaited16 = await registry.totalByteCount
        XCTAssertEqual(t50Awaited16, 250)

        counter.release(.task, identifier: "pin-order-test")
        assertNoLeaks(counter)
    }

    func testPinDuplicateAndInvalidValuesRejected() async throws {
        let registry = LongShotPinRegistry()
        let item = try await registry.pin(
            id: try LongShotPinEntryID("pin-a"),
            resourceID: try ResourceID("res-a"),
            byteCount: 100, position: try pinPoint(), scale: 0)
        XCTAssertEqual(item.scale, 0, "缩放零按冻结口径（有限非负）可登记")

        // 重复标识拒绝且登记不变。
        await assertAsyncPluginError(kind: .invalidState) {
            try await registry.pin(
                id: try LongShotPinEntryID("pin-a"),
                resourceID: try ResourceID("res-other"),
                byteCount: 10, position: try self.pinPoint(), scale: 1)
        }
        let t50Awaited15 = await registry.entryCount
        XCTAssertEqual(t50Awaited15, 1)

        // 字节与缩放值校验（登记层）。
        for badBytes in [Int64(0), Int64(-5)] {
            await assertAsyncPluginError(kind: .invalidState) {
                try await registry.pin(
                    id: try LongShotPinEntryID("pin-bad"),
                    resourceID: try ResourceID("res-bad"),
                    byteCount: badBytes, position: try self.pinPoint(), scale: 1)
            }
        }
        for badScale in [-1.0, Double.nan, Double.infinity] {
            let scale = badScale
            await assertAsyncPluginError(kind: .invalidState) {
                try await registry.pin(
                    id: try LongShotPinEntryID("pin-bad"),
                    resourceID: try ResourceID("res-bad"),
                    byteCount: 10, position: try self.pinPoint(), scale: scale)
            }
        }
        let t50Awaited14 = await registry.entryCount
        XCTAssertEqual(t50Awaited14, 1, "全部拒绝不改变登记")

        // 位置/条目构造层同样校验有限非负与字节下限。
        assertThrowsPluginError(kind: .invalidState) {
            _ = try LongShotPinPoint(x: -1, y: 0)
        }
        assertThrowsPluginError(kind: .invalidState) {
            _ = try LongShotPinPoint(x: Double.nan, y: 0)
        }
        assertThrowsPluginError(kind: .invalidState) {
            _ = try LongShotPinnedItem(
                id: try LongShotPinEntryID("x"),
                resourceID: try ResourceID("res-x"),
                byteCount: 0, position: try self.pinPoint(),
                scale: 1, pinnedSequence: 1)
        }
        assertThrowsPluginError(kind: .invalidState) {
            _ = try LongShotPinLimits(maxEntryCount: 0, maxTotalBytes: 100)
        }
    }

    func testPinCountAndBytesLimitsRejectWithoutEviction() async throws {
        let limits = try LongShotPinLimits(maxEntryCount: 2, maxTotalBytes: 1000)
        let registry = LongShotPinRegistry(limits: limits)

        _ = try await registry.pin(
            id: try LongShotPinEntryID("pin-a"),
            resourceID: try ResourceID("res-a"),
            byteCount: 600, position: try pinPoint(), scale: 1)

        // 总字节超限（600 + 500 > 1000）：拒绝新增，既有不驱逐。
        await assertAsyncPluginError(kind: .quotaExceeded) {
            try await registry.pin(
                id: try LongShotPinEntryID("pin-b"),
                resourceID: try ResourceID("res-b"),
                byteCount: 500, position: try self.pinPoint(), scale: 1)
        }
        let t50Awaited13 = await registry.list().map(\.id.rawValue)
        XCTAssertEqual(t50Awaited13, ["pin-a"])
        let t50Awaited12 = await registry.totalByteCount
        XCTAssertEqual(t50Awaited12, 600)

        // 恰达总字节上限可登记。
        _ = try await registry.pin(
            id: try LongShotPinEntryID("pin-b"),
            resourceID: try ResourceID("res-b"),
            byteCount: 400, position: try pinPoint(), scale: 1)
        let t50Awaited11 = await registry.totalByteCount
        XCTAssertEqual(t50Awaited11, 1000)

        // 条目数已达上限：即便只加 1 字节亦拒绝（计数检查先于字节）。
        await assertAsyncPluginError(kind: .quotaExceeded) {
            try await registry.pin(
                id: try LongShotPinEntryID("pin-c"),
                resourceID: try ResourceID("res-c"),
                byteCount: 1, position: try self.pinPoint(), scale: 1)
        }
        let listAfterQuota = await registry.list()
        XCTAssertEqual(listAfterQuota.map(\.id.rawValue), ["pin-a", "pin-b"],
                       "超限拒绝不驱逐既有条目")

        // 取消回收额度后可再登记。
        let t50Awaited10 = await registry.unpin(id: try LongShotPinEntryID("pin-a"))
        XCTAssertTrue(t50Awaited10)
        _ = try await registry.pin(
            id: try LongShotPinEntryID("pin-c"),
            resourceID: try ResourceID("res-c"),
            byteCount: 1, position: try pinPoint(), scale: 1)
        let t50Awaited9 = await registry.list().map(\.id.rawValue)
        XCTAssertEqual(t50Awaited9, ["pin-b", "pin-c"])
    }

    func testPinSnapshotRoundTripRestoreContinuesSequence() async throws {
        let registry = LongShotPinRegistry()
        _ = try await registry.pin(
            id: try LongShotPinEntryID("pin-a"),
            resourceID: try ResourceID("res-a"),
            byteCount: 100, position: try pinPoint(x: 1, y: 1), scale: 2)
        _ = try await registry.pin(
            id: try LongShotPinEntryID("pin-b"),
            resourceID: try ResourceID("res-b"),
            byteCount: 200, position: try pinPoint(x: 2, y: 2), scale: 1)

        let snapshot = await registry.snapshot()
        XCTAssertEqual(snapshot.formatVersion, LongShotPinSnapshot.currentFormatVersion)
        XCTAssertEqual(snapshot.nextSequence, 3)
        let data = try snapshot.encodedData()
        let decoded = try LongShotPinSnapshot.decoded(from: data)
        XCTAssertEqual(decoded, snapshot, "编解码往返全等")

        let restored = LongShotPinRegistry()
        try await restored.restore(from: data)
        let t50Awaited7 = await restored.list()
        let t50Awaited8 = await registry.list()
        XCTAssertEqual(t50Awaited7, t50Awaited8)
        let t50Awaited6 = await restored.snapshot()
        XCTAssertEqual(t50Awaited6, snapshot)
        let t50Awaited5 = await restored.totalByteCount
        XCTAssertEqual(t50Awaited5, 300)

        // 恢复后序号续接（不与既有序号冲突）。
        let next = try await restored.pin(
            id: try LongShotPinEntryID("pin-c"),
            resourceID: try ResourceID("res-c"),
            byteCount: 10, position: try pinPoint(), scale: 1)
        XCTAssertEqual(next.pinnedSequence, 3)
    }

    /// 篡改快照首条目的指定数值字段后重新编码。
    private func tamperedPinData(
        _ data: Data, field: String, value: Any
    ) throws -> Data {
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any])
        var entries = try XCTUnwrap(object["entries"] as? [[String: Any]])
        entries[0][field] = value
        object["entries"] = entries
        return try JSONSerialization.data(withJSONObject: object)
    }

    func testPinSnapshotDecodeFailureDoesNotAffectRegistry() async throws {
        let registry = LongShotPinRegistry()
        _ = try await registry.pin(
            id: try LongShotPinEntryID("pin-a"),
            resourceID: try ResourceID("res-a"),
            byteCount: 100, position: try pinPoint(), scale: 1)
        let before = await registry.list()
        let validData = try await registry.snapshot().encodedData()

        // 非 JSON 数据、字节数篡改、缩放篡改：恢复全拒绝且登记不变。
        let corrupted: [Data] = [
            Data("not-json".utf8),
            try tamperedPinData(validData, field: "byteCount", value: -5),
            try tamperedPinData(validData, field: "scale", value: -1),
            try tamperedPinData(validData, field: "pinnedSequence", value: 99)
        ]
        for data in corrupted {
            await assertAsyncPluginError(kind: .invalidState) {
                try await registry.restore(from: data)
            }
            let t50Awaited4 = await registry.list()
            XCTAssertEqual(t50Awaited4, before, "解码失败不影响当前登记")
            let t50Awaited3 = await registry.totalByteCount
            XCTAssertEqual(t50Awaited3, 100)
        }
    }

    func testPinRestoreOverLimitsAndForgedVersionRejected() async throws {
        let source = LongShotPinRegistry()
        _ = try await source.pin(
            id: try LongShotPinEntryID("pin-big"),
            resourceID: try ResourceID("res-big"),
            byteCount: 5000, position: try pinPoint(), scale: 1)
        let snapshot = await source.snapshot()

        // 小额度登记器恢复大快照：字节超限拒绝，现状不变。
        let small = LongShotPinRegistry(
            limits: try LongShotPinLimits(maxEntryCount: 10, maxTotalBytes: 100))
        _ = try await small.pin(
            id: try LongShotPinEntryID("pin-keep"),
            resourceID: try ResourceID("res-keep"),
            byteCount: 10, position: try pinPoint(), scale: 1)
        await assertAsyncPluginError(kind: .quotaExceeded) {
            try await small.restore(snapshot: snapshot)
        }
        let t50Awaited2 = await small.list().map(\.id.rawValue)
        XCTAssertEqual(t50Awaited2, ["pin-keep"])

        // 伪造未来格式版本（公开构造可得）恢复拒绝。
        let forged = try LongShotPinSnapshot(
            formatVersion: 2, entries: snapshot.entries,
            nextSequence: snapshot.nextSequence)
        await assertAsyncPluginError(kind: .invalidState) {
            try await small.restore(snapshot: forged)
        }
        let t50Awaited1 = await small.list().map(\.id.rawValue)
        XCTAssertEqual(t50Awaited1, ["pin-keep"])
    }

    // MARK: Finder 批量工具

    func testFinderBatchAllSuccessActionsAndDestinations() async throws {
        let fake = FinderFakeActions()
        let executor = LongShotFinderBatchExecutor(actions: fake)
        let result = await executor.execute(items: [
            try finderItem("shots/a.png", .revealInFinder),
            try finderItem("shots/b.png", .moveToTrash),
            try finderItem(
                "shots/c.png",
                .copyToDirectory(
                    destination: try LongShotFinderCopyDestination("shots/out")))
        ])

        XCTAssertEqual(result.succeededCount, 3)
        XCTAssertEqual(result.failedCount, 0)
        XCTAssertEqual(result.cancelledCount, 0)
        XCTAssertTrue(result.isCompleteSuccess)
        XCTAssertEqual(
            result.items.map(\.fileIdentifier),
            ["shots/a.png", "shots/b.png", "shots/c.png"])
        XCTAssertEqual(
            result.items.map(\.actionKind),
            [.revealInFinder, .moveToTrash, .copyToDirectory])
        XCTAssertEqual(result.items.map(\.outcome), [.succeeded, .succeeded, .succeeded])
        XCTAssertEqual(fake.calls, [
            "shots/a.png|revealInFinder",
            "shots/b.png|moveToTrash",
            "shots/c.png|copyToDirectory:shots/out"
        ])
    }

    func testFinderBatchPartialFailureSummarizedWithoutRollbackOrPathEcho() async throws {
        let fake = FinderFakeActions()
        // 缝隙失败消息故意夹带绝对路径：执行器只记录类别，不得回显原文。
        fake.fail(
            path: "shots/b.png",
            with: PluginError.permissionDenied(
                "Finder 拒绝访问 /Users/secret-user/private/b.png（凭据面夹带）"))
        let executor = LongShotFinderBatchExecutor(actions: fake)
        let result = await executor.execute(items: [
            try finderItem("shots/a.png", .revealInFinder),
            try finderItem("shots/b.png", .moveToTrash),
            try finderItem("shots/c.png", .revealInFinder)
        ])

        XCTAssertEqual(result.succeededCount, 2)
        XCTAssertEqual(result.failedCount, 1)
        XCTAssertEqual(result.cancelledCount, 0)
        XCTAssertFalse(result.isCompleteSuccess)
        XCTAssertEqual(result.items[0].outcome, .succeeded)
        XCTAssertEqual(
            result.items[1].outcome, .failed(failureKind: .permissionDenied))
        XCTAssertEqual(result.items[2].outcome, .succeeded,
                       "部分失败不回滚、不阻断后续项")
        XCTAssertEqual(fake.calls.count, 3, "失败项之后仍逐项触达缝隙")

        let rendered = String(describing: result)
        XCTAssertFalse(rendered.contains("/Users"), "结果不得回显绝对路径")
        XCTAssertFalse(rendered.contains("secret-user"))
        XCTAssertFalse(rendered.contains("凭据面夹带"), "结果不得回显缝隙错误原文")
    }

    func testFinderBatchGenericFailureRecordedAsUnknownKind() async throws {
        let fake = FinderFakeActions()
        fake.failGenerically(path: "shots/x.png")
        let executor = LongShotFinderBatchExecutor(actions: fake)
        let result = await executor.execute(items: [
            try finderItem("shots/x.png", .moveToTrash)
        ])
        XCTAssertEqual(result.failedCount, 1)
        XCTAssertEqual(result.items.first?.outcome, .failed(failureKind: nil),
                       "非 PluginError 失败只记未知类别")
    }

    func testFinderBatchCancellationStopsRemainingItems() async throws {
        let barrier = TaskBarrier(name: "finder-batch")
        let fake = FinderFakeActions(barrier: barrier, gatedPath: "shots/a.png")
        let executor = LongShotFinderBatchExecutor(actions: fake)
        let counter = ResourceCounter()
        counter.acquire(.task, identifier: "finder-batch-task")

        let items = [
            try finderItem("shots/a.png", .revealInFinder),
            try finderItem("shots/b.png", .moveToTrash),
            try finderItem("shots/c.png", .revealInFinder)
        ]
        let batchTask = Task {
            await executor.execute(items: items)
        }
        // 首项已触达缝隙并挂起于屏障后取消：首项与剩余项全部 cancelled，
        // 后续项不再触达缝隙（屏障等待被取消确定性唤醒）。
        try await barrier.waitForArrivals(1, at: "finder-in-flight")
        batchTask.cancel()
        let result = await batchTask.value

        XCTAssertEqual(result.cancelledCount, 3)
        XCTAssertEqual(result.succeededCount, 0)
        XCTAssertEqual(
            result.items.map(\.outcome),
            [.cancelled, .cancelled, .cancelled])
        XCTAssertEqual(fake.calls, ["shots/a.png|revealInFinder"],
                       "取消后剩余项不再触达缝隙")

        barrier.release(phase: "finder-in-flight")
        counter.release(.task, identifier: "finder-batch-task")
        assertNoLeaks(counter)
    }

    func testFinderBatchDeduplicationAndEmptyBatch() async throws {
        let fake = FinderFakeActions()
        let executor = LongShotFinderBatchExecutor(actions: fake)

        let empty = await executor.execute(items: [])
        XCTAssertTrue(empty.isCompleteSuccess, "空批次直接成功")
        XCTAssertEqual(empty.items.count, 0)
        XCTAssertEqual(fake.calls.count, 0)

        // 同文件同动作重复去重；同文件不同动作保留。
        let destination = try LongShotFinderCopyDestination("out")
        let result = await executor.execute(items: [
            try finderItem("shots/a.png", .revealInFinder),
            try finderItem("shots/a.png", .revealInFinder),
            try finderItem("shots/a.png", .moveToTrash),
            try finderItem("shots/a.png", .copyToDirectory(destination: destination)),
            try finderItem("shots/a.png", .copyToDirectory(destination: destination)),
            try finderItem("shots/b.png", .revealInFinder)
        ])
        XCTAssertEqual(result.items.count, 4, "重复项不进入结果（首次优先）")
        XCTAssertEqual(
            result.items.map(\.actionKind),
            [.revealInFinder, .moveToTrash, .copyToDirectory, .revealInFinder])
        XCTAssertEqual(fake.calls, [
            "shots/a.png|revealInFinder",
            "shots/a.png|moveToTrash",
            "shots/a.png|copyToDirectory:out",
            "shots/b.png|revealInFinder"
        ], "每唯一项至多触达缝隙一次")
        XCTAssertTrue(result.isCompleteSuccess)
    }

    func testFinderRelativeReferenceValidation() throws {
        // 合法相对引用与文件名投影。
        let reference = try LongShotFinderFileReference("shots/sub/a.png")
        XCTAssertEqual(reference.fileName, "a.png")
        XCTAssertEqual(reference.resultIdentifier, "shots/sub/a.png")
        XCTAssertEqual(
            try LongShotFinderFileReference("a.png").fileName, "a.png")

        for invalid in [
            "/Users/someone/a.png", // 绝对路径
            "../a.png", // 越界段
            "shots/../a.png",
            "shots//a.png", // 空段
            "shots/./a.png",
            "https://example.com/a.png", // scheme
            "", // 空值
            "shots\\a.png" // 反斜杠
        ] {
            assertThrowsPluginError(kind: .invalidState) {
                _ = try LongShotFinderFileReference(invalid)
            }
        }
        // 复制目标目录同口径校验。
        assertThrowsPluginError(kind: .invalidState) {
            _ = try LongShotFinderCopyDestination("/tmp/out")
        }
        assertThrowsPluginError(kind: .invalidState) {
            _ = try LongShotPinFrameID("")
        }
    }
}
