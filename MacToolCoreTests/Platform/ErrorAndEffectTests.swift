//
// ErrorAndEffectTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T02 错误模型与副作用分类测试（docs/plugin-sdk-protocol.md 第 5、12 节）：
// - 保留 kind 与保留 RPC code 双向映射；
// - 应用错误代码仅允许非保留正整数；
// - EffectKind / SideEffectOutcome / RetryAdvice 的线上字符串按协议
//   文档取值（通过真实 Codable 输出验证，而非只比较常量）；
// - 解码拒绝未知字符串。
//

import CoreTypes
import XCTest

final class ErrorAndEffectTests: XCTestCase {
    // MARK: kind ↔ 保留 RPC code 映射

    func testReservedKindToCodeMappingMatchesProtocol() {
        XCTAssertEqual(PlatformErrorKind.invalidState.reservedRPCCode, 1001)
        XCTAssertEqual(PlatformErrorKind.permissionDenied.reservedRPCCode, 1002)
        XCTAssertEqual(PlatformErrorKind.dependencyUnavailable.reservedRPCCode, 1003)
        XCTAssertEqual(PlatformErrorKind.cancelled.reservedRPCCode, 1004)
        XCTAssertEqual(PlatformErrorKind.deadlineExceeded.reservedRPCCode, 1005)
        XCTAssertEqual(PlatformErrorKind.resourceExpired.reservedRPCCode, 1006)
        XCTAssertEqual(PlatformErrorKind.quotaExceeded.reservedRPCCode, 1007)
        XCTAssertEqual(PlatformErrorKind.outcomeUnknown.reservedRPCCode, 1008)
        XCTAssertEqual(PlatformErrorKind.staleGeneration.reservedRPCCode, 1009)
        XCTAssertEqual(PlatformErrorKind.businessFailure.reservedRPCCode, 1100)
        XCTAssertEqual(PlatformErrorKind.revisionConflict.reservedRPCCode, 1101)
        // kind 数量与保留 code 数量一致，映射双射。
        XCTAssertEqual(PlatformErrorKind.allCases.count, 11)
        XCTAssertEqual(Set(PlatformErrorKind.allCases.map(\.reservedRPCCode)).count, 11)
    }

    func testReservedCodeToKindReverseLookup() {
        XCTAssertEqual(PlatformErrorKind(reservedRPCCode: 1001), .invalidState)
        XCTAssertEqual(PlatformErrorKind(reservedRPCCode: 1009), .staleGeneration)
        XCTAssertEqual(PlatformErrorKind(reservedRPCCode: 1002), .permissionDenied)
        XCTAssertEqual(PlatformErrorKind(reservedRPCCode: 1101), .revisionConflict)
        // 保留 code 常量与协议文档一致（1001–1009、1100、1101）。
        XCTAssertEqual(ReservedRPCCode.invalidState, 1001)
        XCTAssertEqual(ReservedRPCCode.outcomeUnknown, 1008)
        XCTAssertEqual(ReservedRPCCode.businessFailure, 1100)
        // JSON-RPC 标准 code 与任意其他值不映射保留 kind。
        XCTAssertNil(PlatformErrorKind(reservedRPCCode: -32700))
        XCTAssertNil(PlatformErrorKind(reservedRPCCode: 0))
        XCTAssertNil(PlatformErrorKind(reservedRPCCode: 1500))
    }

    // MARK: 应用错误代码

    func testApplicationErrorCodeAcceptsNonReservedPositiveIntegers() throws {
        XCTAssertEqual(try ApplicationErrorCode(1).value, 1)
        XCTAssertEqual(try ApplicationErrorCode(1500).value, 1500)
        XCTAssertEqual(try ApplicationErrorCode(1102).value, 1102)
        XCTAssertEqual(try ApplicationErrorCode(12345).value, 12345)
    }

    func testApplicationErrorCodeRejectsReservedAndNonPositive() {
        for reserved in [1001, 1002, 1003, 1004, 1005, 1006, 1007, 1008, 1009, 1100, 1101] {
            XCTAssertThrowsError(try ApplicationErrorCode(reserved)) { error in
                XCTAssertEqual(error as? ApplicationErrorCodeError, .reserved(reserved))
            }
        }
        XCTAssertThrowsError(try ApplicationErrorCode(0)) { error in
            XCTAssertEqual(error as? ApplicationErrorCodeError, .nonPositive)
        }
        XCTAssertThrowsError(try ApplicationErrorCode(-5))
    }

    // MARK: 副作用与重试类型的线上字符串（经 Codable 验证）

    func testEffectKindWireStringsMatchProtocol() throws {
        let encoder = JSONEncoder()
        for (kind, wire) in [
            (EffectKind.pure, "pure"),
            (EffectKind.localMutation, "localMutation"),
            (EffectKind.remoteMutation, "remoteMutation")
        ] {
            let data = try encoder.encode(kind)
            XCTAssertEqual(String(data: data, encoding: .utf8), "\"\(wire)\"")
            XCTAssertEqual(kind.rawValue, wire)
        }
        // 分类别：仅 remoteMutation / localMutation 属于状态变更。
        XCTAssertFalse(EffectKind.pure.isMutating)
        XCTAssertTrue(EffectKind.localMutation.isMutating)
        XCTAssertTrue(EffectKind.remoteMutation.isMutating)
        // 插件不能单方面把副作用类别变成"可安全重试"的类型。
        XCTAssertEqual(Set(EffectKind.allCases), [.pure, .localMutation, .remoteMutation])
    }

    func testSideEffectOutcomeAndRetryAdviceWireStrings() throws {
        let encoder = JSONEncoder()
        for (outcome, wire) in [
            (SideEffectOutcome.none, "none"),
            (SideEffectOutcome.committed, "committed"),
            (SideEffectOutcome.unknown, "unknown")
        ] {
            let data = try encoder.encode(outcome)
            XCTAssertEqual(String(data: data, encoding: .utf8), "\"\(wire)\"")
        }
        for (advice, wire) in [
            (RetryAdvice.never, "never"),
            (RetryAdvice.safe, "safe"),
            (RetryAdvice.afterUserAction, "afterUserAction")
        ] {
            let data = try encoder.encode(advice)
            XCTAssertEqual(String(data: data, encoding: .utf8), "\"\(wire)\"")
        }
    }

    // MARK: Codable 往返与解码拒绝

    func testErrorAndEffectCodableRoundTrip() throws {
        let decoder = JSONDecoder()
        for kind in PlatformErrorKind.allCases {
            let decoded = try decoder.decode(PlatformErrorKind.self, from: JSONEncoder().encode(kind))
            XCTAssertEqual(decoded, kind)
        }
        for outcome in SideEffectOutcome.allCases {
            let decoded = try decoder.decode(SideEffectOutcome.self, from: JSONEncoder().encode(outcome))
            XCTAssertEqual(decoded, outcome)
        }
        for advice in RetryAdvice.allCases {
            let decoded = try decoder.decode(RetryAdvice.self, from: JSONEncoder().encode(advice))
            XCTAssertEqual(decoded, advice)
        }
        let code = try ApplicationErrorCode(2000)
        let decodedCode = try decoder.decode(ApplicationErrorCode.self, from: JSONEncoder().encode(code))
        XCTAssertEqual(decodedCode, code)
    }

    func testErrorAndEffectDecodingRejectsUnknownStrings() {
        let decoder = JSONDecoder()
        XCTAssertThrowsError(try decoder.decode(PlatformErrorKind.self, from: Data("\"unknownKind\"".utf8)))
        XCTAssertThrowsError(try decoder.decode(SideEffectOutcome.self, from: Data("\"maybe\"".utf8)))
        XCTAssertThrowsError(try decoder.decode(RetryAdvice.self, from: Data("\"sometimes\"".utf8)))
        XCTAssertThrowsError(try decoder.decode(EffectKind.self, from: Data("\"pureful\"".utf8)))
        // 应用错误代码解码同样校验保留冲突与非正数。
        XCTAssertThrowsError(try decoder.decode(ApplicationErrorCode.self, from: Data("1002".utf8)))
        XCTAssertThrowsError(try decoder.decode(ApplicationErrorCode.self, from: Data("-1".utf8)))
        XCTAssertThrowsError(try decoder.decode(ApplicationErrorCode.self, from: Data("0".utf8)))
    }

    // MARK: 文档示例整体映射（kind + outcome + retry 组合）

    func testDocumentedErrorExampleKinds() {
        // 第 12 节示例：复制命令能力未授权 → kind=permissionDenied,
        // outcome=none, retry=afterUserAction, code=1002。
        let example = PlatformErrorKind.permissionDenied
        XCTAssertEqual(example.reservedRPCCode, 1002)
        XCTAssertEqual(SideEffectOutcome.none.rawValue, "none")
        XCTAssertEqual(RetryAdvice.afterUserAction.rawValue, "afterUserAction")
        // 断线/超时不确定副作用 → outcomeUnknown 禁止自动重试。
        XCTAssertEqual(PlatformErrorKind.outcomeUnknown.reservedRPCCode, 1008)
    }
}
