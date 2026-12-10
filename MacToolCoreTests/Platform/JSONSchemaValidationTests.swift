//
// JSONSchemaValidationTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T03 受限 JSON Schema 子集：校验器行为边界测试
// （docs/plugin-development.md 第 5.1 节）：
// - 文档示例 inputSchema / outputSchema / settings.schema 的正反例；
// - 缺项（required）、额外字段（additionalProperties: false）、枚举、
//   const、数值边界（含 exclusive 与 multipleOf）、minItems/maxItems/
//   uniqueItems、items 递归校验；
// - Unicode 码点长度：emoji / 组合字符 / 4 字节 UTF-8 字符，
//   验证码点数与 UTF-8/UTF-16 计数的差异；
// - 校验失败带 JSON Path，且与 JSON 解析错误类型严格区分。
//

import CoreTypes
import XCTest

final class JSONSchemaValidationTests: XCTestCase {
    // MARK: 辅助

    private func json(_ text: String) throws -> JSONValue {
        try StrictJSON.parse(text)
    }

    private func failures(
        _ schemaText: String, _ valueText: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> [JSONSchemaValidationFailure] {
        let schema = try JSONSchema.parse(try json(schemaText))
        return schema.validate(try json(valueText))
    }

    private func firstReason(
        _ schemaText: String, _ valueText: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> JSONSchemaValidationFailure {
        let all = try failures(schemaText, valueText, file: file, line: line)
        return try XCTUnwrap(all.first, "应当产生校验失败", file: file, line: line)
    }

    private func keyPath(_ keys: String...) -> JSONPath {
        JSONPath(keys.map(JSONPath.Segment.key))
    }

    // MARK: 文档示例正反例

    private let inputSchema = """
        {
          "type": "object",
          "additionalProperties": false,
          "required": ["text"],
          "properties": {
            "text": { "type": "string", "maxLength": 100000 },
            "collapseSpaces": { "type": "boolean" }
          }
        }
        """

    private let outputSchema = """
        {
          "type": "object",
          "additionalProperties": false,
          "required": ["text", "changed"],
          "properties": {
            "text": { "type": "string", "maxLength": 100000 },
            "changed": { "type": "boolean" }
          }
        }
        """

    private let settingsSchema = """
        {
          "type": "object",
          "additionalProperties": false,
          "properties": {
            "collapseSpaces": { "type": "boolean", "default": true }
          }
        }
        """

    func testInputSchemaAcceptsDocumentExample() throws {
        let schema = try JSONSchema.parse(try json(inputSchema))
        let value = try json(#"{"text": "hello  world", "collapseSpaces": true}"#)
        XCTAssertEqual(schema.validate(value), [])
    }

    func testMissingRequiredIsRejectedWithLocation() throws {
        let failure = try firstReason(inputSchema, #"{"collapseSpaces": true}"#)
        XCTAssertEqual(failure.path, keyPath("text"))
        XCTAssertEqual(failure.reason, .missingProperty("text"))

        let outputFailure = try firstReason(outputSchema, #"{"text": "x"}"#)
        XCTAssertEqual(outputFailure.path, keyPath("changed"))
        XCTAssertEqual(outputFailure.reason, .missingProperty("changed"))
    }

    func testAdditionalPropertiesForbiddenRejectsUnknownFields() throws {
        let failure = try firstReason(inputSchema, #"{"text": "x", "extra": 1}"#)
        XCTAssertEqual(failure.path, keyPath("extra"))
        XCTAssertEqual(failure.reason, .additionalPropertyForbidden("extra"))

        let settingsFailure = try firstReason(settingsSchema, #"{"unknown": false}"#)
        XCTAssertEqual(settingsFailure.reason, .additionalPropertyForbidden("unknown"))
    }

    func testAdditionalPropertiesFalseWithoutPropertiesRejectsEverything() throws {
        // properties 未声明时 additionalProperties: false 仍然生效：
        // 空对象可通过，任何属性都被拒绝并定位。
        let schemaText = #"{"type": "object", "additionalProperties": false}"#
        XCTAssertEqual(try failures(schemaText, "{}"), [])
        let failure = try firstReason(schemaText, #"{"x": 1}"#)
        XCTAssertEqual(failure.path, keyPath("x"))
        XCTAssertEqual(failure.reason, .additionalPropertyForbidden("x"))
    }

    func testAdditionalPropertiesDefaultAllowsUnknownFields() throws {
        let failures = try failures(
            #"{"type": "object", "properties": {"a": {"type": "number"}}}"#,
            #"{"a": 1, "b": true}"#
        )
        XCTAssertEqual(failures, [])
    }

    func testPropertyTypeMismatchIsLocated() throws {
        let failure = try firstReason(inputSchema, #"{"text": 42}"#)
        XCTAssertEqual(failure.path, keyPath("text"))
        XCTAssertEqual(
            failure.reason,
            .typeMismatch(expected: [.string], actual: "integer")
        )
    }

    func testStringTooLongIsRejected() throws {
        let failure = try firstReason(
            inputSchema,
            #"{"text": ""# + String(repeating: "a", count: 100001) + #""}"#
        )
        XCTAssertEqual(
            failure.reason,
            .stringTooLong(maxLength: 100000, actual: 100001)
        )
        XCTAssertEqual(failure.path, keyPath("text"))
    }

    func testSettingsSchemaValidatesBooleans() throws {
        XCTAssertEqual(try failures(settingsSchema, #"{"collapseSpaces": false}"#), [])
        let failure = try firstReason(settingsSchema, #"{"collapseSpaces": "yes"}"#)
        XCTAssertEqual(failure.reason, .typeMismatch(expected: [.boolean], actual: "string"))
    }

    // MARK: 类型数组与类型检查

    func testTypeArrayValidation() throws {
        let schema = try JSONSchema.parse(try json(#"{"type": ["string", "null"]}"#))
        XCTAssertTrue(schema.accepts(.string("x")))
        XCTAssertTrue(schema.accepts(.null))
        XCTAssertFalse(schema.accepts(.number(.int(1))))
        let failure = try XCTUnwrap(schema.validate(.number(.int(1))).first)
        XCTAssertEqual(failure.reason, .typeMismatch(expected: [.string, .null], actual: "integer"))
    }

    func testIntegerTypeRejectsFractionalNumbers() throws {
        let schema = try JSONSchema.parse(try json(#"{"type": "integer"}"#))
        XCTAssertTrue(schema.accepts(.number(.int(3))))
        let failure = try XCTUnwrap(schema.validate(try JSONValue.double(2.5)).first)
        XCTAssertEqual(
            failure.reason,
            .typeMismatch(expected: [.integer], actual: "number")
        )
    }

    func testNumberTypeAcceptsIntegersAndFractions() throws {
        let schema = try JSONSchema.parse(try json(#"{"type": "number"}"#))
        XCTAssertTrue(schema.accepts(.number(.int(3))))
        XCTAssertTrue(schema.accepts(try JSONValue.double(2.5)))
        XCTAssertFalse(schema.accepts(.string("3")))
    }

    func testNoTypeMeansAnyValueAccepted() throws {
        let schema = try JSONSchema.parse(try json("{}"))
        XCTAssertTrue(schema.accepts(.null))
        XCTAssertTrue(schema.accepts(try json("[1, 2]")))
        XCTAssertTrue(schema.accepts(.string("任意")))
    }

    // MARK: enum 与 const

    func testEnumMismatchIsRejected() throws {
        let schema = try JSONSchema.parse(
            try json(#"{"enum": ["asc", "desc"]}"#)
        )
        XCTAssertTrue(schema.accepts(.string("asc")))
        let failure = try XCTUnwrap(schema.validate(.string("random")).first)
        XCTAssertEqual(failure.reason, .notInEnum)
    }

    func testEnumWithMixedTypes() throws {
        let schema = try JSONSchema.parse(
            try json(#"{"enum": ["off", 0, false, null]}"#)
        )
        XCTAssertTrue(schema.accepts(.null))
        XCTAssertTrue(schema.accepts(.number(.int(0))))
        XCTAssertTrue(schema.accepts(.bool(false)))
        XCTAssertFalse(schema.accepts(.string("on")))
    }

    func testConstMismatchIsRejected() throws {
        let schema = try JSONSchema.parse(try json(#"{"const": "v1"}"#))
        XCTAssertTrue(schema.accepts(.string("v1")))
        let failure = try XCTUnwrap(schema.validate(.string("v2")).first)
        XCTAssertEqual(failure.reason, .constMismatch)
    }

    // MARK: 数值边界

    func testNumericBoundsInclusiveAndExclusive() throws {
        XCTAssertEqual(try failures(
            #"{"type": "number", "minimum": 0, "maximum": 10}"#, "0"
        ), [])
        XCTAssertEqual(try failures(
            #"{"type": "number", "minimum": 0, "maximum": 10}"#, "10"
        ), [])
        XCTAssertEqual(try firstReason(
            #"{"type": "number", "minimum": 0, "maximum": 10}"#, "-0.5"
        ).reason, .belowMinimum(minimum: .int(0), actual: try JSONNumber(-0.5)))
        XCTAssertEqual(try firstReason(
            #"{"type": "number", "minimum": 0, "maximum": 10}"#, "10.5"
        ).reason, .aboveMaximum(maximum: .int(10), actual: try JSONNumber(10.5)))

        XCTAssertEqual(try failures(
            #"{"type": "number", "exclusiveMinimum": 0, "exclusiveMaximum": 10}"#, "0.5"
        ), [])
        XCTAssertEqual(try firstReason(
            #"{"type": "number", "exclusiveMinimum": 0, "exclusiveMaximum": 10}"#, "0"
        ).reason, .exclusiveBelow(bound: .int(0), actual: .int(0)))
        XCTAssertEqual(try firstReason(
            #"{"type": "number", "exclusiveMinimum": 0, "exclusiveMaximum": 10}"#, "10"
        ).reason, .exclusiveAbove(bound: .int(10), actual: .int(10)))
    }

    func testMultipleOfValidation() throws {
        XCTAssertEqual(try failures(#"{"type": "integer", "multipleOf": 5}"#, "20"), [])
        XCTAssertEqual(try firstReason(
            #"{"type": "integer", "multipleOf": 5}"#, "21"
        ).reason, .notMultipleOf(divisor: .int(5), actual: .int(21)))
        XCTAssertEqual(try failures(#"{"type": "number", "multipleOf": 0.5}"#, "1.5"), [])
        XCTAssertEqual(try failures(#"{"type": "number", "multipleOf": 0.5}"#, "0"), [])
        XCTAssertFalse(try failures(#"{"type": "number", "multipleOf": 0.1}"#, "0.3").isEmpty)
    }

    // MARK: 数组约束

    func testMinItemsAndMaxItems() throws {
        XCTAssertEqual(try failures(
            #"{"type": "array", "minItems": 1, "maxItems": 3}"#, "[1, 2, 3]"
        ), [])
        XCTAssertEqual(try firstReason(
            #"{"type": "array", "minItems": 1, "maxItems": 3}"#, "[]"
        ).reason, .tooFewItems(minItems: 1, actual: 0))
        XCTAssertEqual(try firstReason(
            #"{"type": "array", "minItems": 1, "maxItems": 3}"#, "[1, 2, 3, 4]"
        ).reason, .tooManyItems(maxItems: 3, actual: 4))
    }

    func testUniqueItemsRejectsDuplicates() throws {
        XCTAssertEqual(try failures(
            #"{"type": "array", "uniqueItems": true}"#, "[1, 2, 3]"
        ), [])
        let failure = try firstReason(
            #"{"type": "array", "uniqueItems": true}"#, #"[1, "a", 1]"#
        )
        XCTAssertEqual(failure.reason, .notUnique)
        XCTAssertEqual(failure.path, .root)
        // false 或缺省时不检查。
        XCTAssertEqual(try failures(
            #"{"type": "array", "uniqueItems": false}"#, #"[1, 1]"#
        ), [])
    }

    func testItemsRecursionWithIndexPaths() throws {
        let failures = try failures(
            #"{"type": "array", "items": {"type": "string", "minLength": 2}}"#,
            #"[ "ok", "a", 5 ]"#
        )
        XCTAssertEqual(failures.count, 2)
        XCTAssertEqual(failures[0].path, JSONPath.root.appending(index: 1))
        XCTAssertEqual(failures[0].reason, .stringTooShort(minLength: 2, actual: 1))
        XCTAssertEqual(failures[1].path, JSONPath.root.appending(index: 2))
        XCTAssertEqual(failures[1].reason, .typeMismatch(expected: [.string], actual: "integer"))
    }

    // MARK: Unicode 码点长度

    func testScalarLengthDiffersFromUTF8AndUTF16Counts() {
        // U+20BB7：码点 1，UTF-8 4 字节，UTF-16 2 单元。
        let fourByte = "\u{20BB7}"
        XCTAssertEqual(JSONStringLength.scalarCount(fourByte), 1)
        XCTAssertEqual(fourByte.utf8.count, 4)
        XCTAssertEqual(fourByte.utf16.count, 2)
        // 组合字符序列：码点 2（不按用户感知字符数折叠）。
        let combining = "e\u{0301}"
        XCTAssertEqual(JSONStringLength.scalarCount(combining), 2)
        XCTAssertEqual(combining.utf8.count, 3)
        // emoji（多标量 ZWJ 序列按标量计）。
        let family = "👩\u{200D}👩\u{200D}👧"
        XCTAssertEqual(JSONStringLength.scalarCount(family), 5)
    }

    func testMaxLengthUsesScalarCountNotUTF16OrBytes() throws {
        // maxLength 1：U+20BB7 码点数为 1，应接受（UTF-16/字节视角会误拒）。
        let schema = try JSONSchema.parse(try json(#"{"type": "string", "maxLength": 1}"#))
        XCTAssertTrue(schema.accepts(.string("\u{20BB7}")))
        XCTAssertFalse(schema.accepts(.string("a\u{20BB7}")))
        let failure = try XCTUnwrap(schema.validate(.string("a\u{20BB7}")).first)
        XCTAssertEqual(failure.reason, .stringTooLong(maxLength: 1, actual: 2))
    }

    func testMinLengthUsesScalarCount() throws {
        let schema = try JSONSchema.parse(try json(#"{"type": "string", "minLength": 2}"#))
        XCTAssertFalse(schema.accepts(.string("\u{20BB7}")))
        XCTAssertTrue(schema.accepts(.string("\u{20BB7}\u{20BB7}")))
        let failure = try XCTUnwrap(schema.validate(.string("👍")).first)
        XCTAssertEqual(failure.reason, .stringTooShort(minLength: 2, actual: 1))
    }

    func testPatternMatchingIsBoundedByScalarLimit() throws {
        let schema = try JSONSchema.parse(try json(
            #"{"type": "string", "pattern": "^a*$"}"#
        ))
        XCTAssertTrue(schema.accepts(.string("aaa")))
        XCTAssertFalse(schema.accepts(.string("bbb")))
        // 超过匹配上限的字符串显式拒绝（patternNotChecked），不静默放行。
        let oversized = String(repeating: "a", count: JSONSchemaLimits.patternMatchingMaxScalars + 1)
        let failure = try XCTUnwrap(schema.validate(.string(oversized)).first)
        XCTAssertEqual(failure.reason, .patternNotChecked(
            pattern: "^a*$",
            actualScalars: JSONSchemaLimits.patternMatchingMaxScalars + 1,
            limit: JSONSchemaLimits.patternMatchingMaxScalars
        ))
    }

    // MARK: 错误类型区分与抛错入口

    func testValidateOrThrowThrowsValidationFailureNotJSONError() throws {
        let schema = try JSONSchema.parse(try json(inputSchema))
        let value = try json(#"{"extra": 1}"#)
        XCTAssertThrowsError(try schema.validateOrThrow(value)) { error in
            XCTAssertTrue(error is JSONSchemaValidationFailure)
            XCTAssertFalse(error is StrictJSONError)
        }
    }

    func testEmptyFailuresMeanAccepted() throws {
        let schema = try JSONSchema.parse(try json(inputSchema))
        XCTAssertEqual(schema.validate(.string("不是对象")), [
            JSONSchemaValidationFailure(
                path: .root,
                reason: .typeMismatch(expected: [.object], actual: "string")
            )
        ])
    }

    func testNestedObjectFailuresCarryFullPaths() throws {
        let failures = try failures(
            """
            {"type": "object", "required": ["outer"],
             "properties": {"outer": {"type": "object", "required": ["inner"]}}}
            """,
            #"{"outer": {}}"#
        )
        XCTAssertEqual(failures.count, 1)
        XCTAssertEqual(failures[0].path, keyPath("outer", "inner"))
        XCTAssertEqual(failures[0].reason, .missingProperty("inner"))
    }
}
