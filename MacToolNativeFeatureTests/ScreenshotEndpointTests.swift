import Foundation
@testable import NativeFeatureRuntime
import XCTest

/// endpoint 白名单：只允许 HTTPS，HTTP 仅限本机回环地址，且拒绝凭据/片段/查询干扰。
final class ScreenshotEndpointTests: XCTestCase {
    func testAcceptsHTTPSHosts() throws {
        XCTAssertEqual(try ScreenshotHTTP.endpoint("https://example.test/v1").host, "example.test")
        XCTAssertEqual(try ScreenshotHTTP.endpoint("https://api.example.test:8443/v1").port, 8443)
        XCTAssertEqual(try ScreenshotHTTP.endpoint("  https://example.test/v1  ").host, "example.test",
                       "首尾空白应被裁剪后接受")
        let uppercase = try ScreenshotHTTP.endpoint("https://EXAMPLE.test/v1")
        XCTAssertEqual(uppercase.host?.lowercased(), "example.test",
                       "主机名应按小写参与白名单判断")
    }

    func testAllowsLoopbackHTTPVariants() throws {
        XCTAssertNoThrow(try ScreenshotHTTP.endpoint("http://localhost:11434/api/chat"))
        XCTAssertNoThrow(try ScreenshotHTTP.endpoint("http://127.0.0.1:8080/ocr"))
        XCTAssertNoThrow(try ScreenshotHTTP.endpoint("http://[::1]:8080/ocr"))
    }

    func testRejectsPlainHTTPForRemoteHosts() {
        XCTAssertThrowsError(try ScreenshotHTTP.endpoint("http://example.test/v1"))
        XCTAssertThrowsError(try ScreenshotHTTP.endpoint("http://192.168.1.10:8080/ocr"))
        XCTAssertThrowsError(try ScreenshotHTTP.endpoint("http://localhost.example.test/v1"))
    }

    func testRejectsNonHTTPSchemes() {
        XCTAssertThrowsError(try ScreenshotHTTP.endpoint("ftp://example.test/v1"))
        XCTAssertThrowsError(try ScreenshotHTTP.endpoint("file:///etc/passwd"))
        XCTAssertThrowsError(try ScreenshotHTTP.endpoint("example.test/v1"))
    }

    func testRejectsEmbeddedCredentials() {
        XCTAssertThrowsError(try ScreenshotHTTP.endpoint("https://user:pw@example.test/v1"))
        XCTAssertThrowsError(try ScreenshotHTTP.endpoint("https://user@example.test/v1"))
    }

    func testRejectsFragment() {
        XCTAssertThrowsError(try ScreenshotHTTP.endpoint("https://example.test/v1#hidden"))
    }

    func testRejectsMissingHostAndEmptyAddress() {
        XCTAssertThrowsError(try ScreenshotHTTP.endpoint(""))
        XCTAssertThrowsError(try ScreenshotHTTP.endpoint("   "))
        XCTAssertThrowsError(try ScreenshotHTTP.endpoint("https:///v1"))
    }

    func testEncodeUsesUppercaseHexAndKeepsUnreservedCharacters() {
        XCTAssertEqual(ScreenshotHTTP.encode("abc-._~123"), "abc-._~123")
        XCTAssertEqual(ScreenshotHTTP.encode("a b"), "a%20b")
        XCTAssertEqual(ScreenshotHTTP.encode("/?#&"), "%2F%3F%23%26")
        XCTAssertEqual(ScreenshotHTTP.encode("截图"), "%E6%88%AA%E5%9B%BE")
    }

    func testFormSortsKeysAndEncodesValues() {
        let body = ScreenshotHTTP.form(["b": "two words", "a": "1"])
        XCTAssertEqual(String(bytes: body, encoding: .utf8), "a=1&b=two%20words")
    }
}
