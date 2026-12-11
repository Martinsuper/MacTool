//
// JSONSchemaTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T03 受限 JSON Schema 子集：结构解析与构造边界测试
// （docs/plugin-development.md 第 5.1 节、docs/plugin-sdk-protocol.md 第 2.1 节）：
// - 文档示例（inputSchema / outputSchema / settings.schema）可解析；
// - $ref 与未知关键字显式拒绝，绝不静默忽略；
// - default 元数据可读取但校验器不自动注入；
// - 跨字段约束、类型数组、Codable 往返与严格 JSON 入口。
//

import CoreTypes
import XCTest

final class JSONSchemaTests: XCTestCase {
    // MARK: 辅助

    private func json(_ text: String) throws -> JSONValue {
        try StrictJSON.parse(text)
    }

    private func parseFails(
        _ text: String, expected: JSONSchemaParseFailure,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        do {
            _ = try JSONSchema.parse(try json(text))
            XCTFail("应当拒绝该 schema", file: file, line: line)
        } catch let failure as JSONSchemaParseFailure {
            XCTAssertEqual(failure, expected, file: file, line: line)
        } catch {
            XCTFail("错误类型不符：\(error)", file: file, line: line)
        }
    }

    private func path(_ keys: String...) -> JSONPath {
        JSONPath(keys.map(JSONPath.Segment.key))
    }

    private let inputSchemaText = """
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

    private let outputSchemaText = """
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

    private let settingsSchemaText = """
        {
          "type": "object",
          "additionalProperties": false,
          "properties": {
            "collapseSpaces": { "type": "boolean", "default": true }
          }
        }
        """

    // MARK: 文档示例解析

    func testDocumentExamplesParse() throws {
        let input = try JSONSchema.parse(try json(inputSchemaText))
        XCTAssertEqual(input.types, [.object])
        XCTAssertEqual(input.required, ["text"])
        XCTAssertEqual(input.additionalProperties, false)
        XCTAssertEqual(input.properties?["text"]?.maxLength, 100000)
        XCTAssertEqual(input.properties?["collapseSpaces"]?.types, [.boolean])

        let output = try JSONSchema.parse(try json(outputSchemaText))
        XCTAssertEqual(output.required, ["text", "changed"])

        let settings = try JSONSchema.parse(try json(settingsSchemaText))
        XCTAssertNil(settings.required)
        XCTAssertEqual(settings.properties?["collapseSpaces"]?.defaultValue, .bool(true))
    }

    func testParseFromStrictJSONBytesAndText() throws {
        let fromBytes = try JSONSchema.parse(Array(inputSchemaText.utf8))
        let fromText = try JSONSchema.parse(inputSchemaText)
        XCTAssertEqual(fromBytes, fromText)
    }

    func testSchemaIsHashableAndCodableRoundTrip() throws {
        let schema = try JSONSchema.parse(try json(inputSchemaText))
        let copy = try JSONSchema.parse(try json(inputSchemaText))
        XCTAssertEqual(schema, copy)
        XCTAssertEqual(Set([schema, copy]).count, 1)

        let data = try JSONEncoder().encode(schema)
        let decoded = try JSONDecoder().decode(JSONSchema.self, from: data)
        XCTAssertEqual(decoded, schema)
    }

    func testCodablePathRejectsIllegalSchema() throws {
        let data = try JSONEncoder().encode(try json(#"{"type": "string", "format": "email"}"#))
        XCTAssertThrowsError(try JSONDecoder().decode(JSONSchema.self, from: data)) { error in
            guard case DecodingError.dataCorrupted = error else {
                return XCTFail("应为 dataCorrupted：\(error)")
            }
        }
    }

    // MARK: 类型与结构

    func testTypeArrayIsSupported() throws {
        let schema = try JSONSchema.parse(try json(#"{"type": ["string", "null"]}"#))
        XCTAssertEqual(schema.types, [.string, .null])
    }

    func testSchemaMustBeObject() {
        parseFails("1", expected: JSONSchemaParseFailure(path: .root, reason: .notAnObject))
        parseFails("\"x\"", expected: JSONSchemaParseFailure(path: .root, reason: .notAnObject))
    }

    func testInvalidTypeValuesAreRejected() {
        parseFails(
            #"{"type": "integer42"}"#,
            expected: JSONSchemaParseFailure(
                path: path("type"), reason: .invalidTypeValue
            )
        )
        parseFails(
            #"{"type": []}"#,
            expected: JSONSchemaParseFailure(
                path: path("type"), reason: .invalidTypeValue
            )
        )
        parseFails(
            #"{"type": 42}"#,
            expected: JSONSchemaParseFailure(
                path: path("type"), reason: .invalidTypeValue
            )
        )
        parseFails(
            #"{"type": ["string", 1]}"#,
            expected: JSONSchemaParseFailure(
                path: path("type"), reason: .invalidTypeValue
            )
        )
    }

    // MARK: $ref 显式拒绝

    func testRemoteRefIsRejectedExplicitly() {
        parseFails(
            #"{"$ref": "https://example.com/schema.json"}"#,
            expected: JSONSchemaParseFailure(path: path("$ref"), reason: .refNotAllowed)
        )
        // 本地引用同样不支持：静默放行比显式拒绝更危险。
        parseFails(
            ##"{"$ref": "#/$defs/address"}"##,
            expected: JSONSchemaParseFailure(path: path("$ref"), reason: .refNotAllowed)
        )
        // 嵌套中的 $ref 定位到具体键。
        parseFails(
            #"{"type": "object", "properties": {"text": {"$ref": "https://example.com/x"}}}"#,
            expected: JSONSchemaParseFailure(
                path: path("properties", "text", "$ref"), reason: .refNotAllowed
            )
        )
    }

    // MARK: 未知关键字显式拒绝

    func testUnknownKeywordsAreRejectedNotSilentlyIgnored() {
        for key in ["allOf", "anyOf", "oneOf", "not", "if", "prefixItems", "$defs", "format"] {
            parseFails(
                #"{"type": "string", ""# + key + #"": 1}"#,
                expected: JSONSchemaParseFailure(path: path(key), reason: .unknownKey(key))
            )
        }
    }

    /// 展示元数据键（title/description/x-fieldOrder/x-enumTitles）合法接收并往返保留；
    /// 类型与重复错误显式拒绝。
    func testDisplayMetadataKeywordsAcceptedAndRoundTrip() throws {
        let schema = try JSONSchema.parse(
            #"{"type":"object","x-fieldOrder":["b","a"],"properties":{"a":{"type":"string","title":"甲","description":"说明"},"b":{"type":"string","enum":["x"],"x-enumTitles":{"x":"选项"}}}}"#
        )
        XCTAssertEqual(schema.fieldOrder, ["b", "a"])
        XCTAssertEqual(schema.properties?["a"]?.title, "甲")
        XCTAssertEqual(schema.properties?["a"]?.description, "说明")
        XCTAssertEqual(schema.properties?["b"]?.enumTitles, ["x": "选项"])
        XCTAssertEqual(try JSONSchema.parse(schema.jsonRepresentation), schema)
        parseFails(
            #"{"title":1}"#,
            expected: JSONSchemaParseFailure(
                path: path("title"), reason: .invalidValue(expected: "title 必须是字符串")
            )
        )
        parseFails(
            #"{"x-fieldOrder":["a","a"]}"#,
            expected: JSONSchemaParseFailure(
                path: path("x-fieldOrder"),
                reason: .invalidValue(expected: "x-fieldOrder 不得重复")
            )
        )
        parseFails(
            #"{"x-enumTitles":{"x":1}}"#,
            expected: JSONSchemaParseFailure(
                path: path("x-enumTitles", "x"),
                reason: .invalidValue(expected: "x-enumTitles 的值必须是字符串")
            )
        )
    }

    /// 呈现提示键（x-widget/x-group/x-density/x-icon/x-visibleWhen）合法接收并往返；
    /// 取值越界、与种类不兼容、visibleWhen 结构残缺显式拒绝。
    func testPresentationHintKeywordsAcceptedAndRoundTrip() throws {
        let schema = try JSONSchema.parse(
            #"{"type":"object","x-density":"compact","properties":{"a":{"type":"number","minimum":0,"maximum":10,"x-widget":"slider","x-group":"外观","x-icon":"gauge"},"b":{"type":"string","enum":["x"],"x-widget":"segmented"},"c":{"type":"string","x-widget":"textarea"},"d":{"type":"string","x-visibleWhen":{"field":"a","equals":1}}}}"#
        )
        XCTAssertEqual(schema.density, .compact)
        XCTAssertEqual(schema.properties?["a"]?.widget, .slider)
        XCTAssertEqual(schema.properties?["a"]?.group, "外观")
        XCTAssertEqual(schema.properties?["a"]?.icon, "gauge")
        XCTAssertEqual(schema.properties?["b"]?.widget, .segmented)
        XCTAssertEqual(schema.properties?["c"]?.widget, .textarea)
        XCTAssertEqual(
            schema.properties?["d"]?.visibleWhen,
            JSONSchemaVisibleWhen(field: "a", equals: .number(.int(1)))
        )
        XCTAssertEqual(try JSONSchema.parse(schema.jsonRepresentation), schema)

        parseFails(
            #"{"x-widget":"sparkles"}"#,
            expected: JSONSchemaParseFailure(
                path: path("x-widget"),
                reason: .invalidValue(expected: "x-widget 必须是 default/segmented/slider/textarea 之一")
            )
        )
        parseFails(
            #"{"x-density":"roomy"}"#,
            expected: JSONSchemaParseFailure(
                path: path("x-density"),
                reason: .invalidValue(expected: "x-density 必须是 regular/compact 之一")
            )
        )
        parseFails(
            #"{"type":"integer","minimum":0,"x-widget":"slider"}"#,
            expected: JSONSchemaParseFailure(
                path: path("x-widget"),
                reason: .invalidValue(expected: "x-widget=slider 与字段种类/约束不兼容")
            )
        )
        parseFails(
            #"{"type":"string","x-widget":"segmented"}"#,
            expected: JSONSchemaParseFailure(
                path: path("x-widget"),
                reason: .invalidValue(expected: "x-widget=segmented 与字段种类/约束不兼容")
            )
        )
        parseFails(
            #"{"type":"integer","x-widget":"textarea"}"#,
            expected: JSONSchemaParseFailure(
                path: path("x-widget"),
                reason: .invalidValue(expected: "x-widget=textarea 与字段种类/约束不兼容")
            )
        )
        parseFails(
            #"{"x-group":""}"#,
            expected: JSONSchemaParseFailure(
                path: path("x-group"),
                reason: .invalidValue(expected: "x-group 必须是非空字符串")
            )
        )
        parseFails(
            #"{"x-visibleWhen":{"field":"a"}}"#,
            expected: JSONSchemaParseFailure(
                path: path("x-visibleWhen", "equals"),
                reason: .invalidValue(expected: "x-visibleWhen.equals 必须存在（任意 JSON 值）")
            )
        )
        parseFails(
            #"{"x-visibleWhen":{"field":"a","equals":1,"notEquals":2}}"#,
            expected: JSONSchemaParseFailure(
                path: path("x-visibleWhen", "notEquals"),
                reason: .invalidValue(expected: "x-visibleWhen 仅允许 field/equals 子键")
            )
        )
        parseFails(
            #"{"x-visibleWhen":{"field":"","equals":1}}"#,
            expected: JSONSchemaParseFailure(
                path: path("x-visibleWhen", "field"),
                reason: .invalidValue(expected: "x-visibleWhen.field 必须是非空字符串")
            )
        )
    }

    // MARK: 约束取值校验

    func testNegativeAndWrongTypedLimitsAreRejected() {
        parseFails(
            #"{"type": "string", "minLength": -1}"#,
            expected: JSONSchemaParseFailure(
                path: path("minLength"), reason: .invalidValue(expected: "minLength 必须是非负整数")
            )
        )
        parseFails(
            #"{"type": "string", "maxLength": 1.5}"#,
            expected: JSONSchemaParseFailure(
                path: path("maxLength"), reason: .invalidValue(expected: "maxLength 必须是非负整数")
            )
        )
        parseFails(
            #"{"type": "array", "minItems": -3}"#,
            expected: JSONSchemaParseFailure(
                path: path("minItems"), reason: .invalidValue(expected: "minItems 必须是非负整数")
            )
        )
        parseFails(
            #"{"type": "object", "additionalProperties": {"type": "string"}}"#,
            expected: JSONSchemaParseFailure(
                path: path("additionalProperties"),
                reason: .invalidValue(expected: "additionalProperties 必须是布尔值")
            )
        )
        parseFails(
            #"{"type": "object", "required": []}"#,
            expected: JSONSchemaParseFailure(path: path("required"), reason: .invalidRequired)
        )
        parseFails(
            #"{"type": "object", "required": ["a", "a"]}"#,
            expected: JSONSchemaParseFailure(path: path("required"), reason: .invalidRequired)
        )
        parseFails(
            #"{"enum": []}"#,
            expected: JSONSchemaParseFailure(path: path("enum"), reason: .emptyEnum)
        )
        parseFails(
            #"{"multipleOf": 0}"#,
            expected: JSONSchemaParseFailure(path: path("multipleOf"), reason: .multipleOfNotPositive)
        )
        parseFails(
            #"{"multipleOf": -2}"#,
            expected: JSONSchemaParseFailure(path: path("multipleOf"), reason: .multipleOfNotPositive)
        )
    }

    func testPatternMustCompileAndStayBounded() {
        // 非法正则在解析期显式拒绝（错误文本来自 Foundation，仅断言原因类别）。
        XCTAssertThrowsError(try JSONSchema.parse(try json(#"{"type": "string", "pattern": "["}"#))) { error in
            guard let failure = error as? JSONSchemaParseFailure,
                case .invalidPattern = failure.reason,
                failure.path == path("pattern") else {
                return XCTFail("应为 invalidPattern：\(error)")
            }
        }
        let tooLong = "pattern 超过 \(JSONSchemaLimits.patternMaxBytes) 字节上限"
        let oversized = "{\"type\": \"string\", \"pattern\": \"a" + String(repeating: "b?", count: 3000) + "\"}"
        parseFails(
            oversized,
            expected: JSONSchemaParseFailure(path: path("pattern"), reason: .invalidPattern(tooLong))
        )
        XCTAssertNoThrow(try JSONSchema.parse(try json(#"{"type": "string", "pattern": "^a+$"}"#)))
    }

    func testCrossFieldLimitConflictsAreRejected() {
        parseFails(
            #"{"type": "string", "minLength": 5, "maxLength": 3}"#,
            expected: JSONSchemaParseFailure(
                path: .root, reason: .limitConflict("minLength 大于 maxLength")
            )
        )
        parseFails(
            #"{"type": "array", "minItems": 5, "maxItems": 2}"#,
            expected: JSONSchemaParseFailure(
                path: .root, reason: .limitConflict("minItems 大于 maxItems")
            )
        )
    }

    func testSchemaDepthIsBounded() {
        let levels = JSONSchemaLimits.maxDepth + 1
        let deep = String(repeating: "{\"items\": ", count: levels)
            + "{\"type\": \"string\"}"
            + String(repeating: "}", count: levels)
        XCTAssertThrowsError(try JSONSchema.parse(try json(deep))) { error in
            let failure = try? XCTUnwrap(error as? JSONSchemaParseFailure)
            XCTAssertEqual(failure?.reason, .depthLimitExceeded(limit: JSONSchemaLimits.maxDepth))
        }
    }

    // MARK: default 元数据

    func testDefaultMetadataIsReadableButNeverInjected() throws {
        let settings = try JSONSchema.parse(try json(settingsSchemaText))
        let collapse = try XCTUnwrap(settings.properties?["collapseSpaces"])
        // default 可以读取，供配置层显式应用。
        XCTAssertEqual(collapse.defaultValue, .bool(true))
        XCTAssertEqual(settings.jsonRepresentation["properties"]?["collapseSpaces"]?["default"], .bool(true))
        // 校验不要求存在该字段，也不改写输入、不注入默认值。
        XCTAssertTrue(settings.accepts(try json("{}")))
        XCTAssertTrue(settings.accepts(try json(#"{"collapseSpaces": false}"#)))
        XCTAssertEqual(collapse.defaultValue, .bool(true))
    }

    func testDefaultWithAnyValueIsPreserved() throws {
        let schema = try JSONSchema.parse(try json(#"{"type": "object", "default": {"a": [1, null]}}"#))
        XCTAssertEqual(schema.defaultValue, try json(#"{"a": [1, null]}"#))
    }

    // MARK: 错误类型区分

    func testSchemaErrorTypesStayDistinctFromJSONErrors() {
        // JSON 层错误（重复键）不冒充 schema 错误。
        XCTAssertThrowsError(try JSONSchema.parse(Array(#"{"a": 1, "a": 2}"#.utf8))) { error in
            XCTAssertEqual(
                error as? StrictJSONError,
                .duplicateKey(path: JSONPath.root.appending(key: "a"))
            )
        }
        // schema 校验失败是独立类型（在 JSONSchemaValidationTests 覆盖）。
        do {
            let schema = try JSONSchema.parse(try json(#"{"type": "string"}"#))
            XCTAssertTrue(schema.accepts(.string("x")))
            XCTAssertFalse(schema.accepts(.number(.int(1))))
        } catch {
            XCTFail("不应抛错：\(error)")
        }
    }
}
