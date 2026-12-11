//
// PluginSettingsStoreTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T13 PluginSettingsStore 单元测试：
// - 一次操作快照隔离性：读取快照后更新存储，已持有快照值与版本不变；
// - 缺失字段从 schema.defaultValue 显式应用，且未调用 update 时
//   不产生隐式持久化写入、revision 仍为 0（default 不视作自动写入）；
// - 显式参数优先于快照默认值（effectiveValues 合成）；
// - 并发/过期 expectedRevision 写入触发 revisionConflict 且原数据完整；
// - 非法类型、额外字段与非对象写入被 JSONSchema 拒绝；
// - 路由冲突与未注册路由拒绝、双插件命名空间隔离；
// - 插件停用/休眠状态下配置仍可读写，重开存储后数据与 revision
//   完整恢复；全部测试结束断言无资源泄漏（TemporaryPluginStorage
//   + ResourceCounter）。
//

import CoreTypes
import Foundation
import PluginKernel
import PluginSDK
import XCTest

/// 并发更新结果（测试内收集）。
private enum ConcurrentUpdateOutcome: Sendable {
    case success(Int64)
    case pluginError(PluginError)
    case otherError(String)
}

final class PluginSettingsStoreTests: XCTestCase {
    // MARK: - 夹具

    private func makePluginID() throws -> PluginID {
        try PluginID("com.example.text-tools")
    }

    private func makeRoute() throws -> SettingsRoute {
        try SettingsRoute("com.example.text-tools.general")
    }

    /// 带默认值的对象 schema：collapseSpaces 默认 true、label 默认
    /// 「文本整理」、maxLength 默认 100000；额外字段一律拒绝。
    private func makeSchema() -> JSONSchema {
        JSONSchema(
            types: [.object],
            properties: [
                "collapseSpaces": JSONSchema(types: [.boolean], defaultValue: .bool(true)),
                "label": JSONSchema(
                    types: [.string], defaultValue: .string("文本整理")
                ),
                "maxLength": JSONSchema(
                    types: [.integer], defaultValue: .number(.int(100_000))
                )
            ],
            additionalProperties: false
        )
    }

    /// 以持久化目录构造已注册单路由的存储。
    private func makePersistentStore(
        storage: TemporaryPluginStorage
    ) async throws -> (store: PluginSettingsStore, pluginID: PluginID, route: SettingsRoute) {
        let pluginID = try makePluginID()
        let route = try makeRoute()
        let store = PluginSettingsStore(storageDirectory: storage.rootDirectoryURL)
        try await store.register(pluginID: pluginID, route: route, schema: makeSchema())
        return (store, pluginID, route)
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

    // MARK: - 快照隔离性

    func testSnapshotIsolationAcrossUpdates() async throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer { storage.cleanup() }
        let (store, _, route) = try await makePersistentStore(storage: storage)

        let firstRevision = try await store.update(
            expectedRevision: 0,
            values: .object(["collapseSpaces": .bool(false)]),
            for: route
        )
        XCTAssertEqual(firstRevision, 1)

        let heldSnapshot = try await store.snapshot(as: route)
        XCTAssertEqual(heldSnapshot.route, route)
        XCTAssertEqual(heldSnapshot.revision, 1)
        XCTAssertEqual(heldSnapshot.values["collapseSpaces"], .bool(false))

        let secondRevision = try await store.update(
            expectedRevision: 1,
            values: .object([
                "collapseSpaces": .bool(true),
                "label": .string("新标签")
            ]),
            for: route
        )
        XCTAssertEqual(secondRevision, 2)

        // 已持有的快照不受后续写入影响（值与版本保持不变）。
        XCTAssertEqual(heldSnapshot.revision, 1)
        XCTAssertEqual(heldSnapshot.values["collapseSpaces"], .bool(false))
        XCTAssertEqual(heldSnapshot.values["label"], .string("文本整理"))

        let freshSnapshot = try await store.snapshot(as: route)
        XCTAssertEqual(freshSnapshot.revision, 2)
        XCTAssertEqual(freshSnapshot.values["collapseSpaces"], .bool(true))
        XCTAssertEqual(freshSnapshot.values["label"], .string("新标签"))

        storage.cleanup()
        assertNoLeaks(counter)
    }

    // MARK: - 默认值显式应用与不回写

    func testMissingFieldsApplySchemaDefaultsWithoutPersisting() async throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer { storage.cleanup() }
        let (store, pluginID, route) =
            try await makePersistentStore(storage: storage)

        // 从未写入：快照应显式填入 schema 默认值，revision 仍为 0。
        let snapshot = try await store.snapshot(as: route)
        XCTAssertEqual(snapshot.revision, 0)
        XCTAssertEqual(snapshot.values["collapseSpaces"], .bool(true))
        XCTAssertEqual(snapshot.values["label"], .string("文本整理"))
        XCTAssertEqual(snapshot.values["maxLength"], .number(.int(100_000)))

        // 仅读取不得产生任何持久化写入（default 不视作自动写入）。
        XCTAssertEqual(try storage.listContents(), [])

        // 重开存储并重新注册：仍无落盘数据，revision 仍为 0，
        // 默认值仅由新快照再次显式应用。
        let reopened = PluginSettingsStore(storageDirectory: storage.rootDirectoryURL)
        try await reopened.register(pluginID: pluginID, route: route, schema: makeSchema())
        let reopenedSnapshot = try await reopened.snapshot(as: route)
        XCTAssertEqual(reopenedSnapshot.revision, 0)
        XCTAssertEqual(reopenedSnapshot.values["collapseSpaces"], .bool(true))
        XCTAssertEqual(try storage.listContents(), [])

        storage.cleanup()
        assertNoLeaks(counter)
    }

    // MARK: - 显式参数优先

    func testExplicitOverridesTakePrecedenceInEffectiveValues() async throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer { storage.cleanup() }
        let (store, _, route) = try await makePersistentStore(storage: storage)

        _ = try await store.update(
            expectedRevision: 0,
            values: .object(["label": .string("已保存标签")]),
            for: route
        )
        let snapshot = try await store.snapshot(as: route)
        // 快照中 collapseSpaces 来自 schema 默认值（true）。
        XCTAssertEqual(snapshot.values["collapseSpaces"], .bool(true))

        // 显式参数优先于快照/默认值；未覆盖键保留快照值。
        let explicit: JSONValue = .object(["collapseSpaces": .bool(false)])
        let effective = PluginSettingsStore.effectiveValues(
            snapshot: snapshot, explicitOverrides: explicit
        )
        XCTAssertEqual(effective["collapseSpaces"], .bool(false))
        XCTAssertEqual(effective["label"], .string("已保存标签"))

        // 空覆盖时合成结果即快照值；实例入口与静态入口一致。
        let passthrough = await store.effectiveValues(
            snapshot: snapshot, explicitOverrides: .object([:])
        )
        XCTAssertEqual(passthrough, snapshot.values)

        // 非对象显式参数退回快照值本身（不合成、不报错）。
        let nonObject = PluginSettingsStore.effectiveValues(
            snapshot: snapshot, explicitOverrides: .bool(false)
        )
        XCTAssertEqual(nonObject, snapshot.values)

        storage.cleanup()
        assertNoLeaks(counter)
    }

    // MARK: - revision 冲突

    func testStaleExpectedRevisionThrowsRevisionConflictAndPreservesData() async throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer { storage.cleanup() }
        let (store, _, route) = try await makePersistentStore(storage: storage)

        _ = try await store.update(
            expectedRevision: 0,
            values: .object(["label": .string("原始标签")]),
            for: route
        )

        // 过期 expectedRevision：拒绝且不覆盖。
        await assertThrowsPluginError(kind: .revisionConflict) {
            _ = try await store.update(
                expectedRevision: 0,
                values: .object(["label": .string("过期写入")]),
                for: route
            )
        }

        let snapshot = try await store.snapshot(as: route)
        XCTAssertEqual(snapshot.revision, 1)
        XCTAssertEqual(snapshot.values["label"], .string("原始标签"))

        storage.cleanup()
        assertNoLeaks(counter)
    }

    func testConcurrentUpdatesWithSameExpectedRevisionOnlyOneSucceeds() async throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer { storage.cleanup() }
        let (store, _, route) = try await makePersistentStore(storage: storage)

        _ = try await store.update(
            expectedRevision: 0,
            values: .object(["label": .string("基线")]),
            for: route
        )

        // 两个并发写入携带同一 expectedRevision：恰一个成功、一个冲突。
        let outcomes = await withTaskGroup(of: ConcurrentUpdateOutcome.self) { group in
            for label in ["并发甲", "并发乙"] {
                group.addTask {
                    do {
                        let revision = try await store.update(
                            expectedRevision: 1,
                            values: .object(["label": .string(label)]),
                            for: route
                        )
                        return .success(revision)
                    } catch let error as PluginError {
                        return .pluginError(error)
                    } catch {
                        return .otherError("\(error)")
                    }
                }
            }
            var collected: [ConcurrentUpdateOutcome] = []
            for await outcome in group {
                collected.append(outcome)
            }
            return collected
        }

        var successRevisions: [Int64] = []
        var conflictCount = 0
        for outcome in outcomes {
            switch outcome {
            case .success(let revision):
                successRevisions.append(revision)
            case .pluginError(let error):
                XCTAssertEqual(error.kind, .revisionConflict)
                conflictCount += 1
            case .otherError(let message):
                XCTFail("并发写入出现非预期错误：\(message)")
            }
        }
        XCTAssertEqual(successRevisions, [2])
        XCTAssertEqual(conflictCount, 1)

        let snapshot = try await store.snapshot(as: route)
        XCTAssertEqual(snapshot.revision, 2)

        storage.cleanup()
        assertNoLeaks(counter)
    }

    // MARK: - schema 拒绝

    func testInvalidValuesRejectedBySchemaValidation() async throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer { storage.cleanup() }
        let (store, _, route) = try await makePersistentStore(storage: storage)

        _ = try await store.update(
            expectedRevision: 0,
            values: .object(["label": .string("合法基线")]),
            for: route
        )

        // 类型不符（boolean 字段写入字符串）。
        await assertThrowsPluginError(kind: .businessFailure) {
            _ = try await store.update(
                expectedRevision: 1,
                values: .object(["collapseSpaces": .string("yes")]),
                for: route
            )
        }
        // 额外字段（additionalProperties: false）。
        await assertThrowsPluginError(kind: .businessFailure) {
            _ = try await store.update(
                expectedRevision: 1,
                values: .object(["unknownField": .bool(true)]),
                for: route
            )
        }
        // 非对象写入。
        await assertThrowsPluginError(kind: .invalidState) {
            _ = try await store.update(
                expectedRevision: 1,
                values: .array([.bool(true)]),
                for: route
            )
        }

        // 全部拒绝后原数据与版本完整保留。
        let snapshot = try await store.snapshot(as: route)
        XCTAssertEqual(snapshot.revision, 1)
        XCTAssertEqual(snapshot.values["label"], .string("合法基线"))

        storage.cleanup()
        assertNoLeaks(counter)
    }

    // MARK: - 注册冲突、未注册路由与命名空间隔离

    func testRegistrationConflictUnregisteredRouteAndNamespaceIsolation() async throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer { storage.cleanup() }
        let (store, pluginID, route) =
            try await makePersistentStore(storage: storage)

        // 同路由重复注册（任何插件）均为冲突。
        await assertThrowsPluginError(kind: .invalidState) {
            try await store.register(pluginID: pluginID, route: route, schema: makeSchema())
        }
        let otherPluginID = try PluginID("com.example.other-tools")
        await assertThrowsPluginError(kind: .invalidState) {
            try await store.register(
                pluginID: otherPluginID, route: route, schema: makeSchema()
            )
        }

        // 未注册路由不可读写。
        let unregistered = try SettingsRoute("com.example.text-tools.unknown")
        await assertThrowsPluginError(kind: .invalidState) {
            _ = try await store.snapshot(as: unregistered)
        }
        await assertThrowsPluginError(kind: .invalidState) {
            _ = try await store.update(
                expectedRevision: 0, values: .object([:]), for: unregistered
            )
        }

        // 第二个插件的独立路由互不干扰（命名空间按 PluginID 隔离）。
        let otherRoute = try SettingsRoute("com.example.other-tools.general")
        try await store.register(
            pluginID: otherPluginID, route: otherRoute, schema: makeSchema()
        )
        _ = try await store.update(
            expectedRevision: 0,
            values: .object(["label": .string("另一插件")]),
            for: otherRoute
        )
        let otherSnapshot = try await store.snapshot(as: otherRoute)
        XCTAssertEqual(otherSnapshot.values["label"], .string("另一插件"))
        let resolvedOtherOwner = await store.pluginID(for: otherRoute)
        let resolvedOwner = await store.pluginID(for: route)
        let resolvedRoutes = await store.registeredRoutes().map(\.rawValue)
        XCTAssertEqual(resolvedOtherOwner, otherPluginID)
        XCTAssertEqual(resolvedOwner, pluginID)
        XCTAssertEqual(
            resolvedRoutes,
            [otherRoute.rawValue, route.rawValue].sorted()
        )

        let ownSnapshot = try await store.snapshot(as: route)
        XCTAssertEqual(ownSnapshot.revision, 0)
        XCTAssertEqual(ownSnapshot.values["label"], .string("文本整理"))

        storage.cleanup()
        assertNoLeaks(counter)
    }

    // MARK: - 停用/休眠可读写与重开恢复

    func testDisabledPluginSettingsRemainAccessibleAndPersistAcrossReopen() async throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        defer { storage.cleanup() }
        let (store, pluginID, route) =
            try await makePersistentStore(storage: storage)

        let revision = try await store.update(
            expectedRevision: 0,
            values: .object([
                "collapseSpaces": .bool(false),
                "label": .string("停用期间保存")
            ]),
            for: route
        )
        XCTAssertEqual(revision, 1)

        // 插件已停用/休眠：存储无生命周期门控，同一存储仍可读写。
        let disabledSnapshot = try await store.snapshot(as: route)
        XCTAssertEqual(disabledSnapshot.revision, 1)
        XCTAssertEqual(disabledSnapshot.values["label"], .string("停用期间保存"))
        let nextRevision = try await store.update(
            expectedRevision: 1,
            values: .object(["label": .string("停用期间再写")]),
            for: route
        )
        XCTAssertEqual(nextRevision, 2)

        // 重新初始化指向同一目录：完整恢复持久化数据与 revision。
        let reopened = PluginSettingsStore(storageDirectory: storage.rootDirectoryURL)
        try await reopened.register(pluginID: pluginID, route: route, schema: makeSchema())
        let reopenedSnapshot = try await reopened.snapshot(as: route)
        XCTAssertEqual(reopenedSnapshot.revision, 2)
        XCTAssertEqual(reopenedSnapshot.values["label"], .string("停用期间再写"))
        // 整份替换写入的显式值不含 collapseSpaces，其默认值只在快照中显式
        // 应用（不回写落盘原始值；第二次整份写入后缺失键恢复默认值语义）。
        XCTAssertEqual(reopenedSnapshot.values["collapseSpaces"], .bool(true))

        // 重开后可用新 revision 继续条件写入。
        let continued = try await reopened.update(
            expectedRevision: 2,
            values: .object(["collapseSpaces": .bool(false)]),
            for: route
        )
        XCTAssertEqual(continued, 3)

        storage.cleanup()
        assertNoLeaks(counter)
    }

    func testPurgeClearsDiskAndWarmCacheWithoutAffectingOtherPlugin() async throws {
        let counter = ResourceCounter()
        let storage = try TemporaryPluginStorage(counter: counter)
        let fixture = try await makePersistentStore(storage: storage)
        let otherID = try PluginID("com.example.other")
        let otherRoute = try SettingsRoute("com.example.other.general")
        try await fixture.store.register(pluginID: otherID, route: otherRoute, schema: makeSchema())
        _ = try await fixture.store.update(expectedRevision: 0,
            values: .object(["label": .string("delete")]), for: fixture.route)
        _ = try await fixture.store.update(expectedRevision: 0,
            values: .object(["label": .string("keep")]), for: otherRoute)
        _ = try await fixture.store.snapshot(as: fixture.route)
        try await fixture.store.purge(pluginID: fixture.pluginID)
        try await fixture.store.register(pluginID: fixture.pluginID, route: fixture.route, schema: makeSchema())
        let cleared = try await fixture.store.snapshot(as: fixture.route)
        XCTAssertEqual(cleared.revision, 0)
        XCTAssertEqual(cleared.values["label"], .string("文本整理"))
        let reopened = PluginSettingsStore(storageDirectory: storage.rootDirectoryURL)
        try await reopened.register(pluginID: otherID, route: otherRoute, schema: makeSchema())
        let kept = try await reopened.snapshot(as: otherRoute)
        XCTAssertEqual(kept.values["label"], .string("keep"))
        XCTAssertEqual(kept.revision, 1)
        storage.cleanup()
        assertNoLeaks(counter)
    }

    // MARK: - 注册清单贡献入口与内存模式

    func testRegisterFromManifestContributionAndInMemoryMode() async throws {
        let pluginID = try makePluginID()
        let route = try makeRoute()
        let contribution: SettingsContribution
        do {
            contribution = try SettingsContribution(
                json: .object([
                    "route": .string(route.rawValue),
                    "title": .string("文本整理"),
                    "schema": makeSchema().jsonRepresentation
                ]),
                path: .root
            )
        } catch {
            XCTFail("构造 SettingsContribution 失败：\(error)")
            return
        }

        // 无目录的内存模式：注册、写入、快照与版本推进闭环。
        let store = PluginSettingsStore()
        try await store.register(pluginID: pluginID, contribution: contribution)
        let revision = try await store.update(
            expectedRevision: 0,
            values: .object(["collapseSpaces": .bool(false)]),
            for: route
        )
        XCTAssertEqual(revision, 1)
        let snapshot = try await store.snapshot(as: route)
        XCTAssertEqual(snapshot.revision, 1)
        XCTAssertEqual(snapshot.values["collapseSpaces"], .bool(false))
        XCTAssertEqual(snapshot.values["label"], .string("文本整理"))
    }
}
