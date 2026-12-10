//
// PublicSDKValueTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T06 公开值类型的正反边界测试：
// - 身份值类型（公开初始化器、Codable 往返、非法 ID 拒绝）；
// - ProgressEvent 边界（fraction 0...1 有限数、message ≤ 256 码点、
//   至少一个字段）；
// - PluginError 映射（kind ↔ 保留 code、应用错误码、ErrorData、相等）；
// - 设置/资源值类型与作用域契约（revision、配额、sha256、关闭拒绝）。
//

import CoreTypes
import Foundation
import PluginSDK
import XCTest

final class PublicSDKValueTests: XCTestCase {
    // MARK: 身份值类型

    func testIdentityValueTypesCodableRoundTrip() throws {
        let identities = try SDKFixture.identities()
        let operation = OperationIdentity(
            operationID: try SDKFixture.operationID(),
            parentOperationID: try SDKFixture.operationID("op-parent")
        )

        // PluginIdentity 往返。
        let pluginData = try JSONEncoder().encode(identities.plugin)
        let pluginDecoded = try JSONDecoder().decode(PluginIdentity.self, from: pluginData)
        XCTAssertEqual(pluginDecoded, identities.plugin)
        XCTAssertEqual(pluginDecoded.pluginID.rawValue, "com.example.text-tools")
        XCTAssertEqual(pluginDecoded.pluginVersion.description, "1.0.0")

        // RuntimeIdentity 往返。
        let runtimeData = try JSONEncoder().encode(identities.runtime)
        let runtimeDecoded = try JSONDecoder().decode(RuntimeIdentity.self, from: runtimeData)
        XCTAssertEqual(runtimeDecoded, identities.runtime)
        XCTAssertEqual(runtimeDecoded.sessionID.rawValue, "session-a")
        XCTAssertEqual(runtimeDecoded.generation.rawValue, "gen-a")

        // OperationIdentity 往返（含父操作；ID 为 JSON 字符串，不转数字）。
        let operationData = try JSONEncoder().encode(operation)
        let operationDecoded = try JSONDecoder().decode(OperationIdentity.self, from: operationData)
        XCTAssertEqual(operationDecoded, operation)
        XCTAssertEqual(operationDecoded.parentOperationID?.rawValue, "op-parent")
    }

    func testIdentityConstructionRejectsInvalidIdentifiers() {
        // 非法 ID 在 CoreTypes 构造层即被拒绝，不进入 SDK 值类型。
        XCTAssertThrowsError(try PluginID("Com.Example")) { error in
            XCTAssertTrue(error is IdentifierValidationError)
        }
        XCTAssertThrowsError(try SessionID("has space"))
        XCTAssertThrowsError(try OperationID("../escape"))
        XCTAssertThrowsError(try SemanticVersion(parsing: "01.2.3"))
    }

    func testOperationIdentityHashability() throws {
        let parent = try SDKFixture.operationID("op-parent")
        let child = try SDKFixture.operationID("op-1")
        let left = OperationIdentity(operationID: child, parentOperationID: parent)
        let right = OperationIdentity(operationID: child, parentOperationID: parent)
        XCTAssertEqual(left, right)
        XCTAssertEqual(Set([left, right]).count, 1)
        XCTAssertNotEqual(
            OperationIdentity(operationID: child, parentOperationID: parent),
            OperationIdentity(operationID: child, parentOperationID: nil)
        )
    }

    // MARK: ProgressEvent

    func testProgressEventAcceptsValidCombinations() throws {
        XCTAssertNoThrow(try ProgressEvent(fraction: 0))
        XCTAssertNoThrow(try ProgressEvent(fraction: 1))
        XCTAssertNoThrow(try ProgressEvent(fraction: 0.5, message: "一半"))
        XCTAssertNoThrow(try ProgressEvent(message: "未知名称总量"))
    }

    func testProgressEventRejectsOutOfBoundsFraction() {
        for invalid in [-0.001, 1.001, .nan, .infinity, -.infinity] {
            XCTAssertThrowsError(try ProgressEvent(fraction: invalid)) { error in
                guard let pluginError = error as? PluginError else {
                    return XCTFail("应抛 PluginError，实际 \(error)")
                }
                XCTAssertEqual(pluginError.kind, .invalidState)
                XCTAssertEqual(pluginError.message, "fraction 必须为 0...1 的有限数字")
            }
        }
    }

    func testProgressEventRejectsOverlongMessage() {
        let overlong = String(repeating: "好", count: ProtocolQuotas.progressMessageMaxCodePoints + 1)
        XCTAssertThrowsError(try ProgressEvent(message: overlong))
        // 边界值：恰好 256 码点合法。
        XCTAssertNoThrow(
            try ProgressEvent(message: String(repeating: "好", count: ProtocolQuotas.progressMessageMaxCodePoints))
        )
    }

    func testProgressEventRejectsEmptyEvent() {
        XCTAssertThrowsError(try ProgressEvent()) { error in
            guard let pluginError = error as? PluginError else {
                return XCTFail("应抛 PluginError，实际 \(error)")
            }
            XCTAssertEqual(pluginError.kind, .invalidState)
        }
    }

    // MARK: PluginError

    func testPluginErrorKindMapsToReservedRPCCode() {
        for kind in PlatformErrorKind.allCases {
            let error = PluginError(kind: kind, message: "诊断")
            XCTAssertEqual(error.code, kind.reservedRPCCode)
            XCTAssertEqual(error.kind, kind)
            XCTAssertNil(error.applicationCode)
            let back = PlatformErrorKind(reservedRPCCode: error.code)
            XCTAssertEqual(back, kind)
        }
    }

    func testPluginErrorApplicationCodeMapping() throws {
        let code = try ApplicationErrorCode(42_001)
        let error = PluginError(
            applicationCode: code,
            message: "业务失败",
            outcome: .none,
            retry: .afterUserAction
        )
        XCTAssertEqual(error.code, 42_001)
        XCTAssertEqual(error.kind, nil)
        XCTAssertEqual(error.applicationCode?.value, 42_001)
        // 应用错误映射到 ErrorData 时按 businessFailure 归类。
        XCTAssertEqual(error.errorData.kind, .businessFailure)
        XCTAssertEqual(error.errorData.retry, .afterUserAction)
    }

    func testPluginErrorOutcomeUnknownForbidsAutoRetry() {
        let error = PluginError.outcomeUnknown("上传已派发但连接丢失")
        XCTAssertEqual(error.kind, .outcomeUnknown)
        XCTAssertEqual(error.outcome, .unknown)
        XCTAssertEqual(error.retry, .never)
        XCTAssertEqual(error.errorData.outcome, .unknown)
        XCTAssertEqual(error.isOutcomeUnknown, true)
    }

    func testPluginErrorErrorDataRoundTrip() throws {
        let error = PluginError.permissionDenied(
            "所需能力未获授权",
            operationID: try SDKFixture.operationID("op-copy"),
            details: .object(["capability": .string("clipboard.write")])
        )
        let data = error.errorData
        XCTAssertEqual(data.kind, .permissionDenied)
        XCTAssertEqual(data.outcome, .none)
        XCTAssertEqual(data.retry, .afterUserAction)
        XCTAssertEqual(data.operationID?.rawValue, "op-copy")
        // ErrorData 往返：DTO JSON 表示可重新解析并保持相等。
        let reparsed = try ErrorData(json: data.jsonRepresentation, path: .root)
        XCTAssertEqual(reparsed, data)
    }

    func testPluginErrorEqualityAndHashCode() throws {
        let left = PluginError.cancelled("取消", operationID: try SDKFixture.operationID())
        let right = PluginError.cancelled("取消", operationID: try SDKFixture.operationID())
        XCTAssertEqual(left, right)
        XCTAssertEqual(left.hashValue, right.hashValue)
        XCTAssertNotEqual(
            left,
            PluginError.cancelled("取消", operationID: try SDKFixture.operationID("op-2"))
        )
    }

    func testPluginErrorConvenienceFactoriesPinKinds() {
        XCTAssertEqual(PluginError.deadlineExceeded("超时").kind, .deadlineExceeded)
        XCTAssertEqual(PluginError.quotaExceeded("超额").kind, .quotaExceeded)
        XCTAssertEqual(PluginError.resourceExpired("过期").kind, .resourceExpired)
        XCTAssertEqual(PluginError.staleGeneration("旧代次").kind, .staleGeneration)
        XCTAssertEqual(PluginError.revisionConflict("版本冲突").kind, .revisionConflict)
        XCTAssertEqual(PluginError.dependencyUnavailable("依赖缺失").kind, .dependencyUnavailable)
        XCTAssertEqual(PluginError.invalidState("非法状态").kind, .invalidState)
    }

    // MARK: 设置值类型

    func testSettingsRouteValidation() throws {
        XCTAssertNoThrow(try SettingsRoute("com.example.text-tools.general"))
        XCTAssertThrowsError(try SettingsRoute("com..example"))
        XCTAssertThrowsError(try SettingsRoute("Com.Example"))
        XCTAssertThrowsError(try SettingsRoute(""))
        XCTAssertThrowsError(try SettingsRoute(String(repeating: "a", count: 129)))
    }

    func testSettingsSnapshotValidationAndTypedDecode() throws {
        let route = try SettingsRoute("com.example.text-tools.general")
        let snapshot = try SettingsSnapshot(
            route: route,
            revision: 7,
            values: .object([
                "collapseSpaces": .bool(false),
                "title": .string("文本整理"),
                "limit": .number(.int(10))
            ])
        )
        XCTAssertEqual(snapshot.bool("collapseSpaces"), false)
        XCTAssertEqual(snapshot.string("title"), "文本整理")
        XCTAssertEqual(snapshot.integer("limit"), 10)

        struct Config: Codable, Equatable {
            let collapseSpaces: Bool
        }
        XCTAssertEqual(
            try snapshot.decode(Config.self),
            Config(collapseSpaces: false)
        )

        XCTAssertThrowsError(
            try SettingsSnapshot(route: route, revision: -1, values: .object([:]))
        )
        XCTAssertThrowsError(
            try SettingsSnapshot(route: route, revision: 1, values: .array([]))
        )
    }

    // MARK: 资源值类型与配额

    func testResourceReadRequestQuotaBoundaries() throws {
        let resourceID = try ResourceID("res-1")
        let leaseID = try LeaseID("lease-1")
        XCTAssertNoThrow(
            try ResourceReadRequest(
                resourceID: resourceID, leaseID: leaseID,
                offset: 0, length: Int64(ProtocolQuotas.maxChunkBytes)
            )
        )
        XCTAssertThrowsError(
            try ResourceReadRequest(
                resourceID: resourceID, leaseID: leaseID,
                offset: -1, length: 10
            )
        )
        XCTAssertThrowsError(
            try ResourceReadRequest(
                resourceID: resourceID, leaseID: leaseID,
                offset: 0, length: Int64(ProtocolQuotas.maxChunkBytes) + 1
            )
        ) { error in
            guard let pluginError = error as? PluginError else {
                return XCTFail("应抛 PluginError，实际 \(error)")
            }
            XCTAssertEqual(pluginError.kind, .quotaExceeded)
        }
    }

    func testResourceWriteRequestRejectsEmptyAndOversizedChunks() throws {
        let resourceID = try ResourceID("res-1")
        let leaseID = try LeaseID("lease-1")
        XCTAssertThrowsError(
            try ResourceWriteRequest(
                resourceID: resourceID, leaseID: leaseID,
                offset: 0, data: Data(), sha256: SDKFixture.sha256Empty
            )
        )
        let oversized = Data(count: ProtocolQuotas.maxChunkBytes + 1)
        XCTAssertThrowsError(
            try ResourceWriteRequest(
                resourceID: resourceID, leaseID: leaseID,
                offset: 0, data: oversized, sha256: SDKFixture.sha256Empty
            )
        ) { error in
            XCTAssertTrue((error as? PluginError)?.kind == .quotaExceeded)
        }
    }

    func testResourceDigestFormatValidation() throws {
        XCTAssertThrowsError(
            try ResourceReadChunk(data: Data([1]), sha256: "ABCD", isFinal: true)
        )
        let uppercase = SDKFixture.sha256Empty.uppercased()
        XCTAssertThrowsError(
            try ResourceReadChunk(data: Data([1]), sha256: uppercase, isFinal: true)
        )
        XCTAssertNoThrow(
            try ResourceReadChunk(data: Data([1]), sha256: SDKFixture.sha256Empty, isFinal: true)
        )
        XCTAssertThrowsError(
            try ResourceSealRequest(
                resourceID: try ResourceID("res-1"), leaseID: try LeaseID("lease-1"),
                totalByteLength: 10, sha256: "zz"
            )
        )
    }

    func testResourceLeaseValidationAndFlow() async throws {
        // create → read → write → seal → retain → release 的类型化闭环。
        let context = try OperationContextFixture.makeContext()
        let resources = ResourcesDouble()
        let lease = try await resources.create(
            ResourceCreateRequest(
                purpose: "示例输出",
                media: try ResourceMediaMetadata(
                    json: .object(["mediaType": .string("image/png")]), path: .root
                ),
                expectedByteLength: 12
            ),
            operation: context
        )
        XCTAssertEqual(lease.access, .writable)
        let chunk = try await resources.read(
            ResourceReadRequest(
                resourceID: lease.resourceID, leaseID: lease.leaseID,
                offset: 0, length: 12
            ),
            operation: context
        )
        XCTAssertTrue(chunk.isFinal)
        let confirmation = try await resources.write(
            ResourceWriteRequest(
                resourceID: lease.resourceID, leaseID: lease.leaseID,
                offset: 0, data: Data(count: 12), sha256: SDKFixture.sha256Empty
            ),
            operation: context
        )
        XCTAssertEqual(confirmation.committedOffset, 12)
        let sealed = try await resources.seal(
            ResourceSealRequest(
                resourceID: lease.resourceID, leaseID: lease.leaseID,
                totalByteLength: 12, sha256: SDKFixture.sha256Empty
            ),
            operation: context
        )
        XCTAssertEqual(sealed.byteLength, 12)
        let retained = try await resources.retain(
            ResourceRetainRequest(
                resourceID: lease.resourceID, leaseID: lease.leaseID,
                purpose: "输出交接", requestedDurationMs: 1_000
            ),
            operation: context
        )
        XCTAssertEqual(retained.expiresInMs, 1_000)
        let released = try await resources.release(
            ResourceReleaseRequest(resourceID: lease.resourceID, leaseID: lease.leaseID),
            operation: context
        )
        XCTAssertTrue(released)
        let outstanding = await resources.outstandingLeases
        XCTAssertEqual(outstanding, 0, "闭环后无在途租约")

        // 非法租约值：负长度/负时长拒绝。
        XCTAssertThrowsError(
            try ResourceLease(
                resourceID: lease.resourceID, leaseID: lease.leaseID,
                access: .readOnly, byteLength: -1
            )
        )
        XCTAssertThrowsError(
            try ResourceRetainedLease(newLeaseID: lease.leaseID, expiresInMs: -5)
        )
        XCTAssertThrowsError(
            try ResourceRetainRequest(
                resourceID: lease.resourceID, leaseID: lease.leaseID,
                purpose: "输出交接", requestedDurationMs: 0
            )
        )
    }

    // MARK: 作用域契约

    func testScopeRejectsNewWorkAfterClose() async throws {
        let scope = ScopeDouble()
        try await scope.track(token: ScopeTrackedToken(kind: .task, identifier: "task-1"))
        try await scope.spawn(operation: {})
        await scope.close()
        await scope.close() // 幂等
        let closedTimes = await scope.closedCount
        XCTAssertEqual(closedTimes, 1)

        do {
            try await scope.track(token: ScopeTrackedToken(kind: .task, identifier: "task-2"))
            XCTFail("关闭后拒绝新增令牌")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }
        do {
            try await scope.spawn(operation: {})
            XCTFail("关闭后拒绝新增任务")
        } catch let error as PluginError {
            XCTAssertEqual(error.kind, .invalidState)
        }
        let spawnedCount = await scope.spawnedOperations
        XCTAssertEqual(spawnedCount, 1)
    }

    func testScopeTrackedTokenValidationAndConvenience() throws {
        let lifecycleToken = try LifecycleToken("token-a")
        XCTAssertNoThrow(try ScopeTrackedToken(listener: lifecycleToken))
        XCTAssertNoThrow(try ScopeTrackedToken(hotkey: lifecycleToken))
        XCTAssertNoThrow(try ScopeTrackedToken(lease: try LeaseID("lease-a")))
        XCTAssertThrowsError(try ScopeTrackedToken(kind: .window, identifier: ""))
        XCTAssertThrowsError(try ScopeTrackedToken(kind: .window, identifier: "bad/id"))
        XCTAssertThrowsError(try ScopeTrackedToken(kind: .window, identifier: String(repeating: "a", count: 257)))
    }

    // MARK: 能力定义

    func testCapabilityDefinitionValidation() throws {
        XCTAssertNoThrow(
            try CapabilityDefinition(
                capabilityID: CapabilityID("clipboard.write"),
                purpose: "写入剪贴板",
                effect: .localMutation
            )
        )
        XCTAssertThrowsError(
            try CapabilityDefinition(
                capabilityID: CapabilityID("clipboard.write"),
                purpose: "",
                effect: .localMutation
            )
        )
        XCTAssertThrowsError(
            try CapabilityDefinition(
                capabilityID: CapabilityID("clipboard.write"),
                purpose: String(repeating: "用", count: 129),
                effect: .localMutation
            )
        )
    }

    func testCapabilityClientRequestRecordsOperation() async throws {
        let capabilities = CapabilityDouble(outcome: .success(.string("done")))
        let context = try OperationContextFixture.makeContext()
        let definition = try CapabilityDefinition(
            capabilityID: CapabilityID("clipboard.write"),
            purpose: "写入剪贴板",
            effect: .localMutation
        )
        let output = try await capabilities.request(
            definition: definition, input: .string("hello"), operation: context
        )
        XCTAssertEqual(output, .string("done"))
        let requests = await capabilities.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests[0].capabilityID.rawValue, "clipboard.write")
        XCTAssertEqual(requests[0].operationID.rawValue, "op-1")
    }

    // MARK: 原生生命周期值类型

    func testNativeLifecycleValueTypes() throws {
        let capability = try CapabilityID("screen.capture")
        let snapshot = PermissionStatusSnapshot(capabilityID: capability, status: .denied)
        XCTAssertEqual(snapshot.status, .denied)

        XCTAssertNoThrow(
            try LifecycleSubscriptionDescriptor(
                kind: .screenCapture, capabilityID: capability,
                purpose: "截图能力可用性"
            )
        )
        XCTAssertThrowsError(
            try LifecycleSubscriptionDescriptor(
                kind: .inputTap, capabilityID: capability, purpose: ""
            )
        )

        XCTAssertNoThrow(
            try DynamicHotkeyBinding(
                keyCode: 9, modifiers: [.command, .shift], purpose: "唤起命令面板"
            )
        )
        XCTAssertThrowsError(
            try DynamicHotkeyBinding(
                keyCode: -1, modifiers: [], purpose: "非法键码"
            )
        )
        // 修饰键集合相等语义（command=1<<0=1，shift=1<<3=8）。
        XCTAssertEqual(HotkeyModifiers.command.union(.shift), HotkeyModifiers(rawValue: 9))
        XCTAssertTrue(HotkeyModifiers.command.contains(.command))
    }
}
