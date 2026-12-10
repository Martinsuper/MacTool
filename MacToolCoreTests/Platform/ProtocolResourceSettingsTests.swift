//
// ProtocolResourceSettingsTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T05 资源与设置方法 DTO 测试（docs/plugin-sdk-protocol.md 第 11 节、
// 第 8.1 节 settings 行）：
// - resource.create/read/write/seal/retain/release 与
//   settings.snapshot/update 的正例往返与负例拒绝；
// - 分块最大 256 KiB、Base64/SHA-256 字段格式、非负安全整数校验；
// - resourceID 与 leaseID 不互换、设置路由格式与 revision 范围。
//

import CoreTypes
import PluginSDK
import XCTest

final class ProtocolResourceSettingsTests: XCTestCase {
    // MARK: 辅助

    private let context = ProtocolFixtures.contextJSON

    private func assertRejected(
        method: ProtocolMethod, params json: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let value = try? StrictJSON.parse(json) else {
            return // StrictJSON 词法层已拒绝，同样视为负例通过。
        }
        do {
            try ProtocolMessageValidator.validateParams(method: method, params: value)
            XCTFail("\(method.rawValue) 应拒绝：\(json)", file: file, line: line)
        } catch {
            // 拒绝即通过。
        }
    }

    private func assertResultRejected(
        method: ProtocolMethod, result json: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let value = try? StrictJSON.parse(json) else {
            return // StrictJSON 词法层已拒绝，同样视为负例通过。
        }
        do {
            try ProtocolMessageValidator.validateResult(method: method, result: value)
            XCTFail("\(method.rawValue) result 应拒绝：\(json)", file: file, line: line)
        } catch {
            // 拒绝即通过。
        }
    }

    private func assertAccepted(
        method: ProtocolMethod, params json: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let value = try! StrictJSON.parse(json)
        XCTAssertNoThrow(
            try ProtocolMessageValidator.validateParams(method: method, params: value),
            file: file, line: line
        )
    }

    // MARK: resource.create

    func testResourceCreateNegatives() {
        // 预计长度为负。
        assertRejected(
            method: .resourceCreate,
            params: ProtocolFixtures.replacing(
                ProtocolFixtures.resourceCreateParamsJSON, "2048", "-1"
            )
        )
        // 缺 media。
        assertRejected(
            method: .resourceCreate,
            params: """
                {"context":\(context),"purpose":"upload","expectedByteLength":10}
                """
        )
        // 图像宽度 0。
        assertRejected(
            method: .resourceCreate,
            params: ProtocolFixtures.replacing(
                ProtocolFixtures.resourceCreateParamsJSON,
                #""width":100"#,
                #""width":0"#
            )
        )
        // 非法方向枚举。
        assertRejected(
            method: .resourceCreate,
            params: ProtocolFixtures.replacing(
                ProtocolFixtures.resourceCreateParamsJSON,
                #""orientation":"up""#,
                #""orientation":"sideways""#
            )
        )
        // 创建结果必须为可写租约。
        assertResultRejected(
            method: .resourceCreate,
            result: ProtocolFixtures.replacing(
                ProtocolFixtures.resourceCreateResultJSON, #""access":"writable""#,
                #""access":"readOnly""#
            )
        )
    }

    // MARK: resource.read

    func testResourceReadChunkBounds() {
        // length 0：拒绝。
        assertRejected(
            method: .resourceRead,
            params: ProtocolFixtures.replacing(
                ProtocolFixtures.resourceReadParamsJSON, #""length":4"#, #""length":0"#
            )
        )
        // 负偏移：拒绝。
        assertRejected(
            method: .resourceRead,
            params: ProtocolFixtures.replacing(
                ProtocolFixtures.resourceReadParamsJSON, #""offset":0"#, #""offset":-1"#
            )
        )
        // length 超过 256 KiB：拒绝。
        assertRejected(
            method: .resourceRead,
            params: ProtocolFixtures.replacing(
                ProtocolFixtures.resourceReadParamsJSON,
                #""length":4"#,
                #""length":262145"#
            )
        )
        // length 恰好 256 KiB：接受。
        assertAccepted(
            method: .resourceRead,
            params: ProtocolFixtures.replacing(
                ProtocolFixtures.resourceReadParamsJSON,
                #""length":4"#,
                #""length":262144"#
            )
        )
    }

    func testResourceReadResultFormat() {
        // Base64 非法字符。
        assertResultRejected(
            method: .resourceRead,
            result: ProtocolFixtures.replacing(
                ProtocolFixtures.resourceReadResultJSON, "aGVsbG8=", "aGVs bG8"
            )
        )
        // actualLength 与解码字节数不一致。
        assertResultRejected(
            method: .resourceRead,
            result: ProtocolFixtures.replacing(
                ProtocolFixtures.resourceReadResultJSON, #""actualLength":5"#,
                #""actualLength":4"#
            )
        )
        // SHA-256 大写：拒绝（要求小写十六进制）。
        assertResultRejected(
            method: .resourceRead,
            result: ProtocolFixtures.replacing(
                ProtocolFixtures.resourceReadResultJSON,
                ProtocolFixtures.helloSHA256,
                ProtocolFixtures.helloSHA256.uppercased()
            )
        )
        // SHA-256 长度不足。
        assertResultRejected(
            method: .resourceRead,
            result: ProtocolFixtures.replacing(
                ProtocolFixtures.resourceReadResultJSON,
                ProtocolFixtures.helloSHA256,
                String(ProtocolFixtures.helloSHA256.prefix(63))
            )
        )
    }

    // MARK: resource.write

    func testResourceWriteChunkBounds() throws {
        // 256 KiB 数据：接受（Base64 约 349528 字符）。
        let chunk = Array(repeating: UInt8(0x61), count: 262_144)
        let base64 = Data(chunk).base64EncodedString()
        let value = try StrictJSON.parse(
            """
            {"context":\(context),"resourceID":"res-1","leaseID":"lease-1",\
            "offset":0,"dataBase64":"\(base64)","sha256":"\(ProtocolFixtures.helloSHA256)"}
            """
        )
        XCTAssertNoThrow(
            try ProtocolMessageValidator.validateParams(method: .resourceWrite, params: value)
        )
        // 256 KiB + 1 字节：拒绝。
        let oversized = Array(repeating: UInt8(0x61), count: 262_145)
        let oversizedBase64 = Data(oversized).base64EncodedString()
        assertRejected(
            method: .resourceWrite,
            params: """
                {"context":\(context),"resourceID":"res-1","leaseID":"lease-1",\
                "offset":0,"dataBase64":"\(oversizedBase64)",\
                "sha256":"\(ProtocolFixtures.helloSHA256)"}
                """
        )
        // 空块（Base64 为空）：拒绝。
        assertRejected(
            method: .resourceWrite,
            params: """
                {"context":\(context),"resourceID":"res-1","leaseID":"lease-1",\
                "offset":0,"dataBase64":"","sha256":"\(ProtocolFixtures.helloSHA256)"}
                """
        )
        // 非负偏移校验。
        assertRejected(
            method: .resourceWrite,
            params: ProtocolFixtures.replacing(
                ProtocolFixtures.resourceWriteParamsJSON, #""offset":0"#, #""offset":-5"#
            )
        )
        // 资源与租约 ID 不可互换使用（leaseID 字段放 resourceID 值仍合法，
        // 因为同为不透明 ID；此负例验证 ID 非法值被拒绝）。
        assertRejected(
            method: .resourceWrite,
            params: ProtocolFixtures.replacing(
                ProtocolFixtures.resourceWriteParamsJSON,
                #""resourceID":"res-1""#,
                #""resourceID":"res/1""#
            )
        )
    }

    // MARK: resource.seal / retain / release

    func testResourceSealRetainReleaseNegatives() {
        // 总长度为负。
        assertRejected(
            method: .resourceSeal,
            params: ProtocolFixtures.replacing(
                ProtocolFixtures.resourceSealParamsJSON, "5", "-1"
            )
        )
        // 申请时长 0。
        assertRejected(
            method: .resourceRetain,
            params: ProtocolFixtures.replacing(
                ProtocolFixtures.resourceRetainParamsJSON, "60000", "0"
            )
        )
        // 缺 leaseID。
        assertRejected(
            method: .resourceRelease,
            params: #"{"context":\#(context),"resourceID":"res-1"}"#
        )
        // 释放结果缺 released。
        assertResultRejected(method: .resourceRelease, result: "{}")
        // 续持结果必须提供新租约。
        assertResultRejected(method: .resourceRetain, result: #"{"expiresInMs":100}"#)
    }

    // MARK: 资源未知字段拒绝（业务消息）

    func testResourceUnknownFieldsRejected() {
        assertRejected(
            method: .resourceRead,
            params: ProtocolFixtures.replacing(
                ProtocolFixtures.resourceReadParamsJSON,
                #""length":4"#,
                #""length":4,"hint":true"#
            )
        )
    }

    // MARK: settings.snapshot / settings.update

    func testSettingsRouteValidation() {
        // 大写路由：拒绝。
        assertRejected(
            method: .settingsSnapshot,
            params: """
                {"context":\(context),"route":"com.example.Text-tools.general"}
                """
        )
        // 空段路由：拒绝。
        assertRejected(
            method: .settingsSnapshot,
            params: """
                {"context":\(context),"route":"com..general"}
                """
        )
        // 合法路由：接受。
        assertAccepted(method: .settingsSnapshot, params: ProtocolFixtures.settingsSnapshotParamsJSON)
    }

    func testSettingsRevisionBounds() {
        // revision 为负：拒绝。
        assertResultRejected(
            method: .settingsSnapshot,
            result: ProtocolFixtures.replacing(
                ProtocolFixtures.settingsSnapshotResultJSON, "3", "-1"
            )
        )
        // 缺 expectedRevision：拒绝。
        assertRejected(
            method: .settingsUpdate,
            params: ProtocolFixtures.replacing(
                ProtocolFixtures.settingsUpdateParamsJSON,
                #""expectedRevision":3,"#,
                ""
            )
        )
        // values 非对象：拒绝（整份替换要求完整对象）。
        assertRejected(
            method: .settingsUpdate,
            params: ProtocolFixtures.replacing(
                ProtocolFixtures.settingsUpdateParamsJSON,
                #""values":{"collapseSpaces":false}"#,
                #""values":[1,2]"#
            )
        )
        // 超出安全整数的 revision：拒绝。
        assertResultRejected(
            method: .settingsUpdate,
            result: #"{"revision":9007199254740992}"#
        )
    }

    func testSettingsSnapshotValuesObjectRequired() {
        assertResultRejected(
            method: .settingsSnapshot,
            result: #"{"revision":1,"values":"x"}"#
        )
    }
}
