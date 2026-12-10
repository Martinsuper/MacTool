//
// SemanticVersionTests.swift
// MacTool 插件平台 · MacToolPlatformTests
//
// T02 语义化版本边界测试（SemVer 2.0.0；docs/plugin-sdk-protocol.md 第 2.1 节）：
// - 主/次/修订号与预发布优先级排序（数字段数值比较、数字段小于
//   字母数字段、字母数字段按 ASCII 序、前缀相等时段多者大）；
// - 构建元数据不参与优先级与相等；
// - 非法版本与数值溢出全部拒绝；Codable 往返与解码拒绝。
//

import CoreTypes
import XCTest

final class SemanticVersionTests: XCTestCase {
    // MARK: 合法版本解析

    func testDocumentedVersionFormsParse() throws {
        XCTAssertEqual(try SemanticVersion(parsing: "1.0.0").description, "1.0.0")
        XCTAssertEqual(try SemanticVersion(parsing: "1.2.3").description, "1.2.3")
        XCTAssertEqual(try SemanticVersion(parsing: "10.20.30").description, "10.20.30")
        XCTAssertEqual(try SemanticVersion(parsing: "1.0.0-alpha").description, "1.0.0-alpha")
        XCTAssertEqual(try SemanticVersion(parsing: "1.0.0-alpha.1").description, "1.0.0-alpha.1")
        XCTAssertEqual(try SemanticVersion(parsing: "1.0.0-0.3.7").description, "1.0.0-0.3.7")
        XCTAssertEqual(try SemanticVersion(parsing: "1.0.0-x.7.z.92").description, "1.0.0-x.7.z.92")
        // 预发布标识内的连字符与构建元数据都合法。
        XCTAssertEqual(
            try SemanticVersion(parsing: "1.0.0-x-y.2+build.001").description,
            "1.0.0-x-y.2+build.001"
        )
        // 解析后的分段保持可访问。
        let version = try SemanticVersion(parsing: "1.2.3-rc.1+build.5")
        XCTAssertEqual(version.major, 1)
        XCTAssertEqual(version.minor, 2)
        XCTAssertEqual(version.patch, 3)
        XCTAssertEqual(version.prerelease, ["rc", "1"])
        XCTAssertEqual(version.buildMetadata, ["build", "5"])
        XCTAssertTrue(version.isPrerelease)
        XCTAssertFalse(try SemanticVersion(parsing: "2.0.0").isPrerelease)
    }

    func testComponentInitializerMatchesParser() throws {
        let version = try SemanticVersion(major: 1, minor: 2, patch: 3, prerelease: "alpha.1", build: "b.2")
        XCTAssertEqual(version.description, "1.2.3-alpha.1+b.2")
        XCTAssertEqual(try SemanticVersion(major: 0, minor: 0, patch: 0).description, "0.0.0")
        XCTAssertThrowsError(try SemanticVersion(major: -1, minor: 0, patch: 0)) { error in
            XCTAssertEqual(error as? SemanticVersionError, .negativeComponent)
        }
        XCTAssertThrowsError(try SemanticVersion(major: 1, minor: 0, patch: 0, prerelease: "01"))
        XCTAssertThrowsError(try SemanticVersion(major: 1, minor: 0, patch: 0, build: "b@1"))
    }

    // MARK: 非法版本与溢出

    func testMalformedVersionsAreRejected() {
        assertRejected("")
        assertRejected("v1.0.0")
        assertRejected(" 1.0.0")
        assertRejected("1.0.0 ")
        assertRejected("1")
        assertRejected("1.2")
        assertRejected("1.2.3.4")
        assertRejected("1.0.0-")
        assertRejected("1.0.0+")
        assertRejected("1.0.0-alpha..1")
        assertRejected("1.0.0-alpha.01")
        assertRejected("1.0.0-0.3.7!")
        assertRejected("1.0.0+build@x")
        assertRejected("1.0.0++b")
        assertRejected("01.0.0")
        assertRejected("1.02.0")
        assertRejected("1.0.02")
        assertRejected("-1.0.0")
        assertRejected("1.0.x")
        assertRejected("١.0.0") // 非 ASCII 数字
    }

    func testOverflowingCoreComponentsAreRejected() {
        assertRejected("99999999999999999999.0.0", expected: .coreComponentOverflow("99999999999999999999"))
        assertRejected("1.99999999999999999999.0", expected: .coreComponentOverflow("99999999999999999999"))
        // 恰好不溢出 Int 的大版本号合法。
        XCTAssertNoThrow(try SemanticVersion(parsing: "9007199254740991.0.0"))
    }

    // MARK: 优先级排序（SemVer 2.0.0 §11 标准示例）

    func testStandardSemverOrdering() throws {
        let ordered = [
            "1.0.0-alpha",
            "1.0.0-alpha.1",
            "1.0.0-alpha.beta",
            "1.0.0-beta",
            "1.0.0-beta.2",
            "1.0.0-beta.11",
            "1.0.0-rc.1",
            "1.0.0"
        ]
        for (index, raw) in ordered.enumerated() {
            let version = try SemanticVersion(parsing: raw)
            if index > 0 {
                let previous = try SemanticVersion(parsing: ordered[index - 1])
                XCTAssertLessThan(previous, version, "\(previous) 应小于 \(version)")
            }
            if index + 1 < ordered.count {
                let next = try SemanticVersion(parsing: ordered[index + 1])
                XCTAssertLessThan(version, next, "\(version) 应小于 \(next)")
            }
        }
        // 逆序同样成立。
        for index in (1..<ordered.count) {
            let later = try SemanticVersion(parsing: ordered[index])
            let earlier = try SemanticVersion(parsing: ordered[index - 1])
            XCTAssertGreaterThan(later, earlier)
        }
    }

    func testPrereleaseComparisonRules() throws {
        // 数字段按数值比较：2 < 10（不是字符串序）。
        XCTAssertLessThan(try SemanticVersion(parsing: "1.0.0-2"), try SemanticVersion(parsing: "1.0.0-10"))
        // 数字段小于字母数字段。
        XCTAssertLessThan(try SemanticVersion(parsing: "1.0.0-1"), try SemanticVersion(parsing: "1.0.0-a"))
        // 字母数字段按 ASCII 字节序：大写在前。
        XCTAssertLessThan(try SemanticVersion(parsing: "1.0.0-Alpha"), try SemanticVersion(parsing: "1.0.0-alpha"))
        // 核心三元组优先于预发布。
        XCTAssertLessThan(try SemanticVersion(parsing: "1.9.9"), try SemanticVersion(parsing: "2.0.0-alpha"))
        XCTAssertLessThan(try SemanticVersion(parsing: "1.0.0"), try SemanticVersion(parsing: "1.0.1"))
        XCTAssertLessThan(try SemanticVersion(parsing: "1.9.9"), try SemanticVersion(parsing: "2.0.0"))
    }

    func testBuildMetadataIgnoredInPrecedenceAndEquality() throws {
        let first = try SemanticVersion(parsing: "1.2.3+build.1")
        let second = try SemanticVersion(parsing: "1.2.3+build.999")
        let plain = try SemanticVersion(parsing: "1.2.3")
        XCTAssertEqual(first, second)
        XCTAssertEqual(first, plain)
        XCTAssertFalse(first < second)
        XCTAssertFalse(second < first)
        // Hashable 与相等一致。
        let set: Set<SemanticVersion> = [first, second, plain, try SemanticVersion(parsing: "1.2.4")]
        XCTAssertEqual(set.count, 2)
        // 描述文本保留构建元数据（可诊断），但比较不使用。
        XCTAssertEqual(first.description, "1.2.3+build.1")
        XCTAssertNotEqual(first.description, second.description)
        // 预发布相等参与相等语义。
        XCTAssertNotEqual(try SemanticVersion(parsing: "1.2.3-rc"), plain)
        XCTAssertEqual(try SemanticVersion(parsing: "1.2.3-rc+1"), try SemanticVersion(parsing: "1.2.3-rc+2"))
    }

    // MARK: Codable 往返与解码拒绝

    func testCodableRoundTripPreservesPrereleaseAndBuild() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let original = try SemanticVersion(parsing: "1.2.3-rc.1+build.5")
        let data = try encoder.encode(original)
        XCTAssertEqual(String(data: data, encoding: .utf8), "\"1.2.3-rc.1+build.5\"")
        let decoded = try decoder.decode(SemanticVersion.self, from: data)
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.buildMetadata, original.buildMetadata)
    }

    func testDecodingRejectsInvalidVersionStrings() {
        for raw in ["\"1\"", "\"1.2\"", "\"01.0.0\"", "\"1.0.0-\"", "\"\"", "\"1.0.0+\""] {
            let data = Data(raw.utf8)
            XCTAssertThrowsError(try JSONDecoder().decode(SemanticVersion.self, from: data)) { error in
                XCTAssertTrue(error is DecodingError, "「\(raw)」应解码失败")
            }
        }
    }

    // MARK: 辅助

    private func assertRejected(
        _ raw: String, expected: SemanticVersionError? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        do {
            _ = try SemanticVersion(parsing: raw)
            XCTFail("版本「\(raw)」应被拒绝", file: file, line: line)
        } catch let error as SemanticVersionError {
            if let expected { XCTAssertEqual(error, expected, file: file, line: line) }
        } catch {
            XCTFail("意外错误类型：\(error)", file: file, line: line)
        }
    }
}
