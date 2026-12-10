//
// StrictJSONTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T03 严格 JSON 边界测试（docs/plugin-sdk-protocol.md 第 2.1、6 节）：
// - 非法 UTF-8：截断多字节、过长编码、孤立代理区编码、越界编码、BOM；
// - 重复键：明文重复与转义还原后重复；
// - 非标准语法：尾随逗号、注释、单引号、前导 +、前导零、未转义控制
//   字符、非法转义与不成对代理对；
// - 有界解码：字节、深度、字符串码点数、容器元素数与上限配置校验；
// - 安全整数与非有限数字；序列化往返与转义。
//

import CoreTypes
import XCTest

final class StrictJSONTests: XCTestCase {
    // MARK: 辅助

    private func parseFails(
        _ bytes: [UInt8], bounds: JSONDecodeBounds = .default, expected: StrictJSONError,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        do {
            _ = try StrictJSON.parse(bytes, bounds: bounds)
            XCTFail("应当拒绝该输入", file: file, line: line)
        } catch let error as StrictJSONError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("错误类型不符：\(error)", file: file, line: line)
        }
    }

    private func b(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    // MARK: 合法输入与往返

    func testParseMixedValueAndRoundTrip() throws {
        let text = #"{"a": [1, 2.5, true, null, "x"], "b": {"c": -0.25}}"#
        let value = try StrictJSON.parse(text)
        guard case .object = value else {
            return XCTFail("应解析为对象")
        }
        XCTAssertEqual(value["b"]?["c"], try JSONValue.double(-0.25))
        let encoded = try StrictJSON.parse(StrictJSON.encode(value))
        XCTAssertEqual(encoded, value)
    }

    func testWhitespaceAroundTopLevelValueIsTolerated() throws {
        let value = try StrictJSON.parse(b(" \t\r\n{ \"a\" : 1 }\n "))
        XCTAssertEqual(value["a"], try JSONValue.integer(1))
    }

    func testNumberFormsAndCanonicalization() throws {
        XCTAssertEqual(try StrictJSON.parse("0"), .number(.int(0)))
        XCTAssertEqual(try StrictJSON.parse("-0"), .number(.int(0)))
        XCTAssertEqual(try StrictJSON.parse("1e2"), .number(.int(100)))
        XCTAssertEqual(try StrictJSON.parse("1.5"), try JSONValue.double(1.5))
        XCTAssertEqual(try StrictJSON.parse("-1.5e-3"), try JSONValue.double(-0.0015))
        XCTAssertEqual(
            try StrictJSON.parse("9007199254740991"),
            .number(.int(JSONNumber.maxSafeInteger))
        )
    }

    func testEncodeEscapesAndRoundTrips() throws {
        let string = "引号\" 反斜杠\\ 换行\n 控制符\u{01} emoji 👍"
        let value = JSONValue.string(string)
        let encoded = StrictJSON.encode(value)
        XCTAssertFalse(encoded.contains(0x01))
        XCTAssertEqual(try StrictJSON.parse(encoded), value)
        let text = StrictJSON.encodeString(value)
        XCTAssertTrue(text.contains("\\\""))
        XCTAssertTrue(text.contains("\\\\"))
        XCTAssertTrue(text.contains("\\n"))
        XCTAssertTrue(text.contains("\\u0001"))
        XCTAssertTrue(text.contains("👍"))
    }

    func testEncodeObjectAndArrayFormatting() throws {
        let value = try JSONValue.object([
            "z": .array([try JSONValue.integer(1), .null]),
            "a": .bool(false)
        ])
        let text = StrictJSON.encodeString(value)
        XCTAssertEqual(text, #"{"a":false,"z":[1,null]}"#)
    }

    // MARK: 非法 UTF-8

    func testRejectsTruncatedMultibyteSequence() {
        parseFails([0x22, 0xC3, 0x22], expected: .invalidUTF8(byteOffset: 1))
        parseFails([0x22, 0xE6, 0x96, 0x22], expected: .invalidUTF8(byteOffset: 1))
        parseFails([0xF0, 0x9F, 0x92], expected: .invalidUTF8(byteOffset: 0))
    }

    func testRejectsOverlongEncoding() {
        // 过长编码 0xC0 0x80（应为 0x00）与 0xE0 0x80 0x80。
        parseFails([0xC0, 0x80], expected: .invalidUTF8(byteOffset: 0))
        parseFails([0xE0, 0x80, 0x80], expected: .invalidUTF8(byteOffset: 0))
        parseFails([0xF0, 0x80, 0x80, 0x80], expected: .invalidUTF8(byteOffset: 0))
    }

    func testRejectsSurrogateBytesAndOutOfRangeEncoding() {
        // UTF-16 代理区的三字节编码（U+D800–U+DFFF）。
        parseFails([0xED, 0xA0, 0x80], expected: .invalidUTF8(byteOffset: 0))
        parseFails([0xED, 0xBF, 0xBF], expected: .invalidUTF8(byteOffset: 0))
        // 超出 U+10FFFF 的四字节编码（U+110000 起）。
        parseFails([0xF4, 0x90, 0x80, 0x80], expected: .invalidUTF8(byteOffset: 0))
        // 非法前导/续字节。
        parseFails([0xFF], expected: .invalidUTF8(byteOffset: 0))
        parseFails([0xC2, 0x7F], expected: .invalidUTF8(byteOffset: 0))
    }

    func testRejectsUTF8BOM() {
        parseFails([0xEF, 0xBB, 0xBF] + b("{}"), expected: .utf8BOM)
        parseFails([0xEF, 0xBB, 0xBF] + b("\"x\""), expected: .utf8BOM)
    }

    // MARK: 重复键

    func testRejectsDuplicatePlainKeys() throws {
        parseFails(
            b(#"{"a": 1, "a": 2}"#),
            expected: .duplicateKey(path: JSONPath.root.appending(key: "a"))
        )
    }

    func testRejectsKeysDuplicateAfterEscapeDecoding() {
        // \u0061 还原为 "a"，与明文键重复。
        parseFails(
            b(#"{"\u0061": 1, "a": 2}"#),
            expected: .duplicateKey(path: JSONPath.root.appending(key: "a"))
        )
        parseFails(
            b(#"{"a": 1, "\u0061": 2}"#),
            expected: .duplicateKey(path: JSONPath.root.appending(key: "a"))
        )
        // 嵌套对象中的重复键带完整路径。
        parseFails(
            b(#"{"o": {"b": 1, "\u0062": 2}}"#),
            expected: .duplicateKey(path: JSONPath(["o", "b"].map(JSONPath.Segment.key)))
        )
    }

    // MARK: 非标准语法

    func testRejectsTrailingCommas() {
        parseFails(b("[1, 2, ]"), expected: .trailingComma(path: .root))
        parseFails(b(#"{"a": 1,}"#), expected: .trailingComma(path: .root))
        parseFails(
            b(#"{"a": [1,]}"#),
            expected: .trailingComma(path: JSONPath.root.appending(key: "a"))
        )
    }

    func testRejectsComments() {
        parseFails(b("[1] // ok"), expected: .trailingContent(byteOffset: 4))
        parseFails(b("// lead"), expected: .commentNotAllowed(byteOffset: 0))
        parseFails(b("/* lead */ 1"), expected: .commentNotAllowed(byteOffset: 0))
        parseFails(b("{ /* mid */ }"), expected: .commentNotAllowed(byteOffset: 2))
    }

    func testRejectsSingleQuotes() {
        parseFails(b("{'a': 1}"), expected: .singleQuoteNotAllowed(byteOffset: 1))
        parseFails(b(#"{"a": 'x'}"#), expected: .singleQuoteNotAllowed(byteOffset: 6))
    }

    func testRejectsLeadingPlusAndLeadingZero() {
        parseFails(b("+1"), expected: .invalidNumber(byteOffset: 0))
        parseFails(b("01"), expected: .invalidNumber(byteOffset: 0))
        parseFails(b("-01"), expected: .invalidNumber(byteOffset: 0))
        parseFails(b("1."), expected: .invalidNumber(byteOffset: 0))
        parseFails(b("1e"), expected: .invalidNumber(byteOffset: 0))
        parseFails(b("1e+"), expected: .invalidNumber(byteOffset: 0))
        XCTAssertNoThrow(try StrictJSON.parse("0.5"))
        XCTAssertNoThrow(try StrictJSON.parse("1e+2"))
    }

    func testRejectsUnescapedControlCharacters() {
        parseFails([0x22, 0x0A, 0x22], expected: .unescapedControlCharacter(byteOffset: 1))
        parseFails([0x22, 0x00, 0x22], expected: .unescapedControlCharacter(byteOffset: 1))
        parseFails([0x22, 0x09, 0x22], expected: .unescapedControlCharacter(byteOffset: 1))
        parseFails(b("[1,\n]"), expected: .trailingComma(path: .root))
    }

    func testRejectsInvalidEscapesAndUnpairedSurrogates() {
        parseFails(b(#""\x""#), expected: .invalidEscape(byteOffset: 1))
        parseFails(b(#""\u12""#), expected: .invalidEscape(byteOffset: 1))
        parseFails(b(#""\uD83D""#), expected: .unpairedSurrogate(byteOffset: 1))
        parseFails(b(#""\uD800A""#), expected: .unpairedSurrogate(byteOffset: 1))
        parseFails(b(#""\uDC00""#), expected: .unpairedSurrogate(byteOffset: 1))
    }

    func testAcceptsValidSurrogatePair() throws {
        // U+1F600（😀）= 高代理 D83D + 低代理 DE00。
        let value = try StrictJSON.parse(b(#""\uD83D\uDE00""#))
        XCTAssertEqual(value, .string("\u{1F600}"))
    }

    func testRejectsTrailingContentAndEmptyInput() {
        parseFails(b("1 2"), expected: .trailingContent(byteOffset: 2))
        parseFails(b("{} {}"), expected: .trailingContent(byteOffset: 3))
        parseFails(b("\"a\"garbage"), expected: .trailingContent(byteOffset: 3))
        parseFails(b(""), expected: .emptyInput)
        parseFails(b("{"), expected: .unexpectedEndOfInput)
        parseFails(b("[1,"), expected: .unexpectedEndOfInput)
        parseFails(b("\"abc"), expected: .unexpectedEndOfInput)
    }

    // MARK: 安全整数与非有限数字

    func testRejectsIntegersBeyondSafeRange() throws {
        parseFails(b("9007199254740992"), expected: .unsafeInteger(path: .root))
        parseFails(b("-9007199254740992"), expected: .unsafeInteger(path: .root))
        parseFails(b("99999999999999999999"), expected: .unsafeInteger(path: .root))
        parseFails(b(#"{"n": 9007199254740993}"#), expected: .unsafeInteger(
            path: JSONPath.root.appending(key: "n")
        ))
        XCTAssertEqual(try StrictJSON.parse("9007199254740991"), .number(.int(9_007_199_254_740_991)))
    }

    func testRejectsNonFiniteNumbers() {
        parseFails(b("1e400"), expected: .nonFiniteNumber(byteOffset: 0))
        parseFails(b("-1e400"), expected: .nonFiniteNumber(byteOffset: 0))
        parseFails(b("1e100"), expected: .unsafeInteger(path: .root))
        parseFails(b("NaN"), expected: .unexpectedToken(byteOffset: 0))
        parseFails(b("Infinity"), expected: .unexpectedToken(byteOffset: 0))
    }

    // MARK: 有界解码

    func testByteLimitIsCheckedBeforeParsing() throws {
        let bounds = JSONDecodeBounds(maxBytes: 8)
        // 词法本身合法但超过字节上限：解析前即拒绝，不按非法长度分配。
        XCTAssertThrowsError(try StrictJSON.parse(b("[1, 2, 3, 4]"), bounds: bounds)) { error in
            XCTAssertEqual(error as? StrictJSONError, .byteLimitExceeded(maxBytes: 8))
        }
        XCTAssertNoThrow(try StrictJSON.parse(b("[1,2]"), bounds: bounds))
    }

    func testDepthLimit() throws {
        let bounds = JSONDecodeBounds(maxDepth: 3)
        XCTAssertEqual(try StrictJSON.parse("[[[1]]]", bounds: bounds), .array([
            .array([.array([.number(.int(1))])])
        ]))
        parseFails(b("[[[[1]]]]"), bounds: bounds, expected: .depthLimitExceeded(
            limit: 3, path: JSONPath.root.appending(index: 0).appending(index: 0).appending(index: 0)
        ))
        parseFails(
            b(#"{"a": {"b": {"c": {"d": 1}}}}"#), bounds: bounds,
            expected: .depthLimitExceeded(
                limit: 3,
                path: JSONPath.root.appending(key: "a").appending(key: "b").appending(key: "c")
            )
        )
    }

    func testDefaultDepthAllowsBoundedDeepNesting() throws {
        let depth = 64
        let text = String(repeating: "[", count: depth) + "1" + String(repeating: "]", count: depth)
        var value = try StrictJSON.parse(text)
        // 逐层解包到最内层数组（深度 64 全部允许）。
        for _ in 0..<(depth - 1) {
            guard case .array(let inner) = value else {
                return XCTFail("应为数组嵌套")
            }
            value = inner[0]
        }
        XCTAssertEqual(value, .array([.number(.int(1))]))
    }

    func testStringLengthLimitCountsScalars() throws {
        let bounds = JSONDecodeBounds(maxStringLength: 2)
        XCTAssertNoThrow(try StrictJSON.parse("\"ab\"", bounds: bounds))
        XCTAssertNoThrow(try StrictJSON.parse("\"\u{20BB7}\"", bounds: bounds))
        XCTAssertThrowsError(try StrictJSON.parse("\"abc\"", bounds: bounds)) { error in
            XCTAssertEqual(
                error as? StrictJSONError,
                .stringLimitExceeded(maxLength: 2, path: .root)
            )
        }
        // 对象键同样受限。
        XCTAssertThrowsError(try StrictJSON.parse(#"{"abc": 1}"#, bounds: bounds)) { error in
            XCTAssertEqual(error as? StrictJSONError, .stringLimitExceeded(maxLength: 2, path: .root))
        }
    }

    func testContainerElementLimit() {
        let bounds = JSONDecodeBounds(maxContainerElements: 2)
        parseFails(b("[1, 2, 3]"), bounds: bounds,
            expected: .elementLimitExceeded(maxElements: 2, path: .root))
        parseFails(
            b(#"{"a": 1, "b": 2, "c": 3}"#), bounds: bounds,
            expected: .elementLimitExceeded(maxElements: 2, path: .root)
        )
        // 嵌套容器各自计数。
        XCTAssertNoThrow(try StrictJSON.parse(b("[[1, 2], [3, 4]]"), bounds: bounds))
        XCTAssertThrowsError(try StrictJSON.parse(b("[[1, 2, 3]]"), bounds: bounds)) { error in
            XCTAssertEqual(error as? StrictJSONError, .elementLimitExceeded(
                maxElements: 2, path: JSONPath.root.appending(index: 0)
            ))
        }
    }

    func testBoundsConfigurationIsValidated() {
        XCTAssertThrowsError(try StrictJSON.parse("1", bounds: JSONDecodeBounds(maxBytes: 0))) { error in
            XCTAssertEqual(error as? StrictJSONError, .boundsInvalid("maxBytes 必须为正数"))
        }
        XCTAssertThrowsError(try StrictJSON.parse(
            "1", bounds: JSONDecodeBounds(maxDepth: JSONDecodeBounds.hardMaxDepth + 1)
        )) { error in
            XCTAssertEqual(
                error as? StrictJSONError,
                .boundsInvalid("maxDepth 超过实现硬上限 512")
            )
        }
        XCTAssertNoThrow(try StrictJSON.parse(
            "1", bounds: JSONDecodeBounds(maxDepth: JSONDecodeBounds.hardMaxDepth)
        ))
    }

    // MARK: JSON Path

    func testJSONPathDescription() {
        XCTAssertEqual(JSONPath.root.description, "$")
        XCTAssertEqual(
            JSONPath.root.appending(key: "properties").appending(key: "text").description,
            "$.properties.text"
        )
        XCTAssertEqual(
            JSONPath.root.appending(index: 2).appending(key: "id").description,
            "$[2].id"
        )
        XCTAssertEqual(
            JSONPath.root.appending(key: "with space").description,
            "$[\"with space\"]"
        )
    }

    func testScalarCountHelperDistinguishesEncodings() {
        let mixed = "a\u{20BB7}\u{0301}"
        // 码点 3，UTF-16 单元 4，UTF-8 字节 7。
        XCTAssertEqual(JSONStringLength.scalarCount(mixed), 3)
        XCTAssertEqual(mixed.utf16.count, 4)
        XCTAssertEqual(mixed.utf8.count, 7)
    }
}
