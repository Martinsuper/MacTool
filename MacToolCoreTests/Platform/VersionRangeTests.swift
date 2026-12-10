//
// VersionRangeTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T02 版本范围边界测试（docs/plugin-development.md 第 5.1 节示例
// ">=1.0.0 <2.0.0"）：比较器 AND、边界命中、预发布显式匹配、
// 不支持语法明确拒绝、Codable 往返与解码拒绝。
//

import CoreTypes
import XCTest

final class VersionRangeTests: XCTestCase {
    // MARK: 已审阅示例：>=1.0.0 <2.0.0

    func testReviewedRangeExampleBoundaries() throws {
        let range = try VersionRange(parsing: ">=1.0.0 <2.0.0")
        XCTAssertNil(try? VersionRange(parsing: ""))
        // 下界含入，上界不含。
        XCTAssertTrue(range.contains(try SemanticVersion(parsing: "1.0.0")))
        XCTAssertTrue(range.contains(try SemanticVersion(parsing: "1.0.1")))
        XCTAssertTrue(range.contains(try SemanticVersion(parsing: "1.9.9")))
        XCTAssertFalse(range.contains(try SemanticVersion(parsing: "0.9.9")))
        XCTAssertFalse(range.contains(try SemanticVersion(parsing: "2.0.0")))
        XCTAssertFalse(range.contains(try SemanticVersion(parsing: "3.0.0")))
    }

    func testReviewedRangeExampleExcludesUnmatchedPrereleases() throws {
        let range = try VersionRange(parsing: ">=1.0.0 <2.0.0")
        // 比较器版本都不带预发布 → 任何预发布都不命中。
        XCTAssertFalse(range.contains(try SemanticVersion(parsing: "1.0.0-alpha")))
        XCTAssertFalse(range.contains(try SemanticVersion(parsing: "1.5.0-beta.2")))
        XCTAssertFalse(range.contains(try SemanticVersion(parsing: "2.0.0-alpha")))
    }

    // MARK: 常规比较符与 AND 组合

    func testComparatorsAndConjunction() throws {
        XCTAssertTrue(try VersionRange(parsing: ">1.0.0").contains(try SemanticVersion(parsing: "1.0.1")))
        XCTAssertFalse(try VersionRange(parsing: ">1.0.0").contains(try SemanticVersion(parsing: "1.0.0")))
        XCTAssertTrue(try VersionRange(parsing: "<=2.0.0").contains(try SemanticVersion(parsing: "2.0.0")))
        XCTAssertFalse(try VersionRange(parsing: "<=2.0.0").contains(try SemanticVersion(parsing: "2.0.1")))
        // 单独 < 也不放行预发布（需显式匹配）。
        XCTAssertFalse(try VersionRange(parsing: "<2.0.0").contains(try SemanticVersion(parsing: "2.0.0-alpha")))
        // 多个空格分隔仍为 AND。
        let spaced = try VersionRange(parsing: ">1.0.0    <1.5.0")
        XCTAssertTrue(spaced.contains(try SemanticVersion(parsing: "1.2.3")))
        XCTAssertFalse(spaced.contains(try SemanticVersion(parsing: "1.5.0")))
        XCTAssertFalse(spaced.contains(try SemanticVersion(parsing: "1.0.0")))
        // 裸版本等价于精确匹配。
        let exact = try VersionRange(parsing: "1.2.3")
        XCTAssertTrue(exact.contains(try SemanticVersion(parsing: "1.2.3")))
        XCTAssertFalse(exact.contains(try SemanticVersion(parsing: "1.2.4")))
        XCTAssertTrue(try VersionRange(parsing: "=1.2.3").contains(try SemanticVersion(parsing: "1.2.3")))
    }

    func testPrereleaseExplicitMatching() throws {
        let range = try VersionRange(parsing: ">=1.0.0-alpha <2.0.0")
        // 同三元组且比较器带预发布 → 该预发布序列命中。
        XCTAssertTrue(range.contains(try SemanticVersion(parsing: "1.0.0-alpha")))
        XCTAssertTrue(range.contains(try SemanticVersion(parsing: "1.0.0-beta.11")))
        // 无预发布的版本不受影响。
        XCTAssertTrue(range.contains(try SemanticVersion(parsing: "1.0.0")))
        XCTAssertTrue(range.contains(try SemanticVersion(parsing: "1.7.0")))
        // 不同三元组的预发布未显式匹配 → 排除。
        XCTAssertFalse(range.contains(try SemanticVersion(parsing: "1.5.0-beta")))
        // 预发布还需满足比较器本身。
        XCTAssertFalse(range.contains(try SemanticVersion(parsing: "0.9.0-alpha")))
        // 精确预发布匹配。
        let exactPre = try VersionRange(parsing: "=1.0.0-rc.1")
        XCTAssertTrue(exactPre.contains(try SemanticVersion(parsing: "1.0.0-rc.1")))
        XCTAssertFalse(exactPre.contains(try SemanticVersion(parsing: "1.0.0-rc.2")))
        XCTAssertFalse(exactPre.contains(try SemanticVersion(parsing: "1.0.0")))
    }

    // MARK: 不支持语法明确拒绝

    func testUnsupportedSyntaxIsRejectedExplicitly() {
        assertRangeRejected("^1.0.0", expected: .unsupportedSyntax("^1.0.0"))
        assertRangeRejected("~1.2", expected: .unsupportedSyntax("~1.2"))
        assertRangeRejected("1.0.0 || 2.0.0", expected: .unsupportedSyntax("||"))
        assertRangeRejected(">=1.0.0,<2.0.0", expected: .unsupportedSyntax(">=1.0.0,<2.0.0"))
        assertRangeRejected("*")
        assertRangeRejected("1.0.x")
        assertRangeRejected("")
        assertRangeRejected("   ")
        assertRangeRejected(">=")
        assertRangeRejected(">1.0.0 <")
        assertRangeRejected(">= 1.0.0 <2.0.0")
        assertRangeRejected("1.0.0-")
        // 换行不是合法分隔符。
        assertRangeRejected(">=1.0.0\n<2.0.0")
    }

    func testRangeDescriptionIsCanonical() throws {
        let range = try VersionRange(parsing: ">=1.0.0    <2.0.0")
        XCTAssertEqual(range.description, ">=1.0.0 <2.0.0")
    }

    // MARK: Codable 往返与解码拒绝

    func testRangeCodableRoundTripAndDecodeRejection() throws {
        let original = try VersionRange(parsing: ">=1.0.0 <2.0.0")
        let data = try JSONEncoder().encode(original)
        XCTAssertEqual(String(data: data, encoding: .utf8), "\">=1.0.0 <2.0.0\"")
        let decoded = try JSONDecoder().decode(VersionRange.self, from: data)
        XCTAssertEqual(decoded, original)
        // 往返后语义不变。
        XCTAssertTrue(decoded.contains(try SemanticVersion(parsing: "1.5.0")))
        XCTAssertFalse(decoded.contains(try SemanticVersion(parsing: "2.0.0")))
        // 解码非法表达式失败。
        let bad = Data("\"^1.0.0\"".utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(VersionRange.self, from: bad)) { error in
            XCTAssertTrue(error is DecodingError)
        }
        let empty = Data("\"\"".utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(VersionRange.self, from: empty))
    }

    // MARK: 辅助

    private func assertRangeRejected(
        _ raw: String, expected: VersionRangeError? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        do {
            _ = try VersionRange(parsing: raw)
            XCTFail("范围「\(raw)」应被拒绝", file: file, line: line)
        } catch let error as VersionRangeError {
            if let expected { XCTAssertEqual(error, expected, file: file, line: line) }
        } catch {
            XCTFail("意外错误类型：\(error)", file: file, line: line)
        }
    }
}
