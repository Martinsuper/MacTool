//
// JSONValueTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T02 JSONValue / 数字表示边界测试（docs/plugin-sdk-protocol.md 第 2.1 节）：
// - 安全整数范围 ±(2^53 − 1) 的上下界；
// - NaN / ±Infinity / 越界整数无法通过公开构造、转换或编解码进入消息；
// - null、布尔、字符串、有限数字、数组与对象的构造、访问与往返；
// - 解码拒绝越界整数并保留原因；重复键与严格词法由 T03 负责。
//

import CoreTypes
import XCTest

final class JSONValueTests: XCTestCase {
    // MARK: 安全整数上下界

    func testSafeIntegerBoundsAreAccepted() throws {
        XCTAssertEqual(JSONNumber.maxSafeInteger, 9_007_199_254_740_991)
        XCTAssertEqual(JSONNumber.minSafeInteger, -9_007_199_254_740_991)
        let max = try JSONNumber(JSONNumber.maxSafeInteger)
        XCTAssertEqual(max.intValue, 9_007_199_254_740_991)
        let min = try JSONNumber(JSONNumber.minSafeInteger)
        XCTAssertEqual(min.intValue, -9_007_199_254_740_991)
        XCTAssertEqual(try JSONNumber(0 as Int64).doubleValue, 0)
    }

    func testIntegersBeyondSafeRangeAreRejected() {
        // 2^53 与 -(2^53) 越界（上限是 2^53 − 1）。
        let over = JSONNumber.maxSafeInteger + 1
        let under = JSONNumber.minSafeInteger - 1
        XCTAssertEqual(over, 9_007_199_254_740_992)
        assertIntegerRejected(over)
        assertIntegerRejected(under)
        // 更大的整数同样拒绝。
        assertIntegerRejected(9_223_372_036_854_775_807) // Int64.max
        assertIntegerRejected(-9_223_372_036_854_775_808)
    }

    func testIntegralDoublesBeyondSafeRangeAreRejected() {
        // 2^53 与 1e300 都是整数值且超出安全范围，必须拒绝，
        // 不能伪装成 double 混进消息。
        assertDoubleRejected(9_007_199_254_740_992.0, expected: .integerOutOfSafeRange)
        assertDoubleRejected(1e300, expected: .integerOutOfSafeRange)
        assertDoubleRejected(-1e300, expected: .integerOutOfSafeRange)
    }

    // MARK: 非有限数字

    func testNonFiniteDoublesAreRejected() {
        assertDoubleRejected(Double.nan, expected: .notFinite)
        assertDoubleRejected(Double.infinity, expected: .notFinite)
        assertDoubleRejected(-Double.infinity, expected: .notFinite)
        // 便捷构造同样拒绝。
        XCTAssertThrowsError(try JSONValue.double(.infinity))
        XCTAssertThrowsError(try JSONValue.double(.nan))
    }

    func testFiniteDoublesAreAcceptedAndCanonicalized() throws {
        XCTAssertEqual(try JSONNumber(1.5 as Double).doubleValue, 1.5, accuracy: 0)
        XCTAssertEqual(try JSONNumber(-0.25 as Double).doubleValue, -0.25, accuracy: 0)
        // 整数值的双精度数规范化为整数表示，保证相等语义与往返稳定。
        let zero = try JSONNumber(0.0 as Double)
        XCTAssertTrue(zero.isInteger)
        XCTAssertEqual(zero.intValue, 0)
        XCTAssertEqual(zero, try JSONNumber(0 as Int64))
        let hundred = try JSONNumber(100.0 as Double)
        XCTAssertEqual(hundred, try JSONNumber(100 as Int64))
    }

    // MARK: 构造、访问与结构相等

    func testJSONValueConstructionAndAccessors() throws {
        let value = try JSONValue.object([
            "null": .null,
            "bool": .bool(true),
            "string": .string("a b"),
            "int": try JSONValue.integer(42),
            "double": try JSONValue.double(1.5),
            "array": .array([.null, .bool(false), .string("x")])
        ])
        XCTAssertEqual(value["null"], .null)
        XCTAssertEqual(value["bool"], .bool(true))
        XCTAssertEqual(value["string"], .string("a b"))
        XCTAssertEqual(value["int"], .number(try JSONNumber(42 as Int64)))
        XCTAssertEqual(value["double"], .number(try JSONNumber(1.5 as Double)))
        XCTAssertEqual(value["array"]?[1], .bool(false))
        XCTAssertNil(value["missing"])
        XCTAssertNil(value[0])
        XCTAssertFalse(value.isNull)
        XCTAssertEqual(JSONValue.null.isNull, true)
    }

    func testJSONValueEqualitySemantics() throws {
        XCTAssertEqual(JSONValue.null, JSONValue.null)
        XCTAssertNotEqual(JSONValue.bool(true), JSONValue.bool(false))
        XCTAssertNotEqual(JSONValue.string("1"), .number(try JSONNumber(1 as Int64)))
        XCTAssertEqual(
            try JSONValue.object(["a": .null]),
            try JSONValue.object(["a": .null])
        )
        XCTAssertNotEqual(
            try JSONValue.array([.null]),
            try JSONValue.array([.null, .null])
        )
    }

    // MARK: Codable 往返

    func testJSONValueCodableRoundTrip() throws {
        let original = try JSONValue.object([
            "null": JSONValue.null,
            "bool": JSONValue.bool(false),
            "string": JSONValue.string("插件 🛠 text"),
            "int": try JSONValue.integer(-9007199254740991),
            "fraction": try JSONValue.double(3.5),
            "array": JSONValue.array([.null, .bool(true), .string("s")]),
            "nested": JSONValue.object(["k": JSONValue.array([.null])])
        ])
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
        XCTAssertEqual(decoded, original)
    }

    func testIntegerAndFractionKeepDistinctRepresentationAfterRoundTrip() throws {
        func roundTrip(_ value: JSONValue) throws -> JSONNumber {
            let wrapped = JSONValue.object(["v": value])
            let data = try JSONEncoder().encode(wrapped)
            let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
            guard case .number(let number) = decoded["v"] else {
                throw NSError(domain: "test", code: 1)
            }
            return number
        }
        // 整数往返后仍是整数表示（序号、限额等整数语义不漂移）。
        let integer = try roundTrip(try JSONValue.integer(32))
        XCTAssertTrue(integer.isInteger)
        XCTAssertEqual(integer.intValue, 32)

        // 小数往返后仍区分于整数。
        let fraction = try roundTrip(try JSONValue.double(0.5))
        XCTAssertFalse(fraction.isInteger)
        XCTAssertEqual(fraction.doubleValue, 0.5, accuracy: 0)
    }

    // MARK: 解码拒绝

    func testDecodingRejectsUnsafeIntegerLiterals() {
        // 手写 JSON 中的越界整数不能进入消息。
        let over2pow53 = #"{"v": 9007199254740992}"#
        assertScalarDecodeRejected(over2pow53)
        let int64max = #"{"v": 9223372036854775807}"#
        assertScalarDecodeRejected(int64max)
        // 1e300 数值是整数且越界，同样拒绝。
        assertScalarDecodeRejected(#"{"v": 1e300}"#)
        // 1e400 超出 Double 表示范围，也必须失败而不是得到 Infinity。
        assertScalarDecodeRejected(#"{"v": 1e400}"#)
        // 上界内的合法值正常解码。
        XCTAssertNoThrow(try decodeScalar(#"{"v": 9007199254740991}"#))
        XCTAssertNoThrow(try decodeScalar(#"{"v": -9007199254740991}"#))
        XCTAssertNoThrow(try decodeScalar(#"{"v": 9007199254740991.0}"#))
    }

    func testDecodingAcceptsDocumentedJSONShapes() throws {
        // 文档示例：初始化协商额度对象。
        let limitsJSON = #"{"limits": {"maxFrameBytes": 1048576, "maxRequestsInFlight": 32}}"#
        let decoded = try JSONDecoder().decode(JSONValue.self, from: Data(limitsJSON.utf8))
        XCTAssertEqual(decoded["limits"]?["maxFrameBytes"], .number(try JSONNumber(1_048_576 as Int64)))
        XCTAssertEqual(decoded["limits"]?["maxRequestsInFlight"], .number(try JSONNumber(32 as Int64)))
    }

    func testDecodingRejectsNonJSONValues() {
        // 布尔/字符串等基本类型的错配由解码器本身拒绝。
        assertScalarDecodeRejected(#"{"v": "unclosed}"#)
        assertScalarDecodeRejected(#"{"v": tru}"#)
    }

    // MARK: 辅助

    private func decodeScalar(_ json: String) throws -> JSONValue {
        let decoded = try JSONDecoder().decode([String: JSONValue].self, from: Data(json.utf8))
        guard let value = decoded["v"] else { throw NSError(domain: "test", code: 1) }
        return value
    }

    private func assertScalarDecodeRejected(
        _ json: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try decodeScalar(json), file: file, line: line) { error in
            XCTAssertTrue(
                error is DecodingError,
                "应得到 DecodingError，实际：\(error)", file: file, line: line
            )
        }
    }

    private func assertIntegerRejected(
        _ value: Int64, file: StaticString = #filePath, line: UInt = #line
    ) {
        do {
            _ = try JSONNumber(value)
            XCTFail("整数 \(value) 应被拒绝", file: file, line: line)
        } catch let error as JSONNumberError {
            XCTAssertEqual(error, .integerOutOfSafeRange, file: file, line: line)
        } catch {
            XCTFail("意外错误类型：\(error)", file: file, line: line)
        }
    }

    private func assertDoubleRejected(
        _ value: Double, expected: JSONNumberError,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        do {
            _ = try JSONNumber(value)
            XCTFail("数字 \(value) 应被拒绝", file: file, line: line)
        } catch let error as JSONNumberError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("意外错误类型：\(error)", file: file, line: line)
        }
    }
}
