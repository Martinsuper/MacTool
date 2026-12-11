import AppKit
@testable import NativeFeatureRuntime
import XCTest

/// 机密类型过滤与基础取词的确定性测试。使用独立的临时粘贴板与独立 UserDefaults suite，
/// 不读写系统粘贴板，也不依赖真实应用状态。
@MainActor
final class ClipboardCaptureTests: XCTestCase {
    private struct Environment {
        let board: NSPasteboard
        let defaults: UserDefaults
        let suite: String
    }

    private func makeEnvironment() -> Environment {
        let suite = "MacTool.ClipboardCaptureTests.\(UUID().uuidString)"
        let board = NSPasteboard(name: .init("MacTool.ClipboardCaptureTests.\(UUID().uuidString)"))
        board.clearContents()
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        return Environment(board: board, defaults: defaults, suite: suite)
    }

    private func tearDown(_ environment: Environment) {
        environment.board.releaseGlobally()
        environment.defaults.removePersistentDomain(forName: environment.suite)
    }

    private func write(_ environment: Environment, _ configure: (NSPasteboardItem) -> Void) {
        let item = NSPasteboardItem()
        configure(item)
        XCTAssertTrue(environment.board.writeObjects([item]))
    }

    // MARK: - 基础取词

    func testCapturesPlainTextWithStableFingerprint() throws {
        let environment = makeEnvironment()
        defer { tearDown(environment) }
        write(environment) { $0.setString("hello world", forType: .string) }

        let capture = try XCTUnwrap(ClipboardCapture.read(environment.board, preferences: environment.defaults))
        XCTAssertEqual(capture.title, "hello world")
        XCTAssertEqual(capture.kind, .text)
        XCTAssertEqual(capture.items.count, 1)
        XCTAssertEqual(capture.items.first?[NSPasteboard.PasteboardType.string.rawValue], Data("hello world".utf8))
        XCTAssertEqual(capture.fingerprint.count, 64)
        XCTAssertTrue(capture.fingerprint.allSatisfy { "0123456789abcdef".contains($0) })

        let repeatCapture = try XCTUnwrap(ClipboardCapture.read(environment.board, preferences: environment.defaults))
        XCTAssertEqual(repeatCapture.fingerprint, capture.fingerprint, "同一内容重复读取的指纹必须一致")
        XCTAssertEqual(repeatCapture.items, capture.items)
    }

    func testDifferentContentProducesDifferentFingerprint() throws {
        let environment = makeEnvironment()
        defer { tearDown(environment) }
        write(environment) { $0.setString("first", forType: .string) }
        let first = try XCTUnwrap(ClipboardCapture.read(environment.board, preferences: environment.defaults))
        write(environment) { $0.setString("second", forType: .string) }
        let second = try XCTUnwrap(ClipboardCapture.read(environment.board, preferences: environment.defaults))
        XCTAssertNotEqual(first.fingerprint, second.fingerprint)
    }

    func testReturnsNilForEmptyPasteboard() {
        let environment = makeEnvironment()
        defer { tearDown(environment) }
        XCTAssertNil(ClipboardCapture.read(environment.board, preferences: environment.defaults))
    }

    func testFallsBackToKindNameWithoutPlainText() throws {
        let environment = makeEnvironment()
        defer { tearDown(environment) }
        write(environment) { $0.setString("<b>rich</b>", forType: .html) }
        let capture = try XCTUnwrap(ClipboardCapture.read(environment.board, preferences: environment.defaults))
        XCTAssertEqual(capture.kind, .text)
        XCTAssertEqual(capture.title, ClipEntry.Kind.text.name)
        XCTAssertEqual(capture.items.first?[NSPasteboard.PasteboardType.html.rawValue], Data("<b>rich</b>".utf8))
    }

    func testFileCaptureUsesFileNameAsTitle() throws {
        let environment = makeEnvironment()
        defer { tearDown(environment) }
        write(environment) {
            $0.setString("file:///Users/test/report%20final.pdf", forType: .fileURL)
            $0.setString("/Users/test/report final.pdf", forType: .string)
        }
        let capture = try XCTUnwrap(ClipboardCapture.read(environment.board, preferences: environment.defaults))
        XCTAssertEqual(capture.kind, .file, "文件类型优先于纯文本")
        XCTAssertEqual(capture.title, "report final.pdf")
    }

    func testHonorsEnabledKinds() {
        let environment = makeEnvironment()
        defer { tearDown(environment) }
        environment.defaults.set(["image"], forKey: "mactool.clipboard.types")
        write(environment) { $0.setString("text only", forType: .string) }
        XCTAssertNil(ClipboardCapture.read(environment.board, preferences: environment.defaults), "关闭文字采集后不应记录纯文本")
    }

    func testCapturesImageWhenOnlyImageBytesPresent() throws {
        let environment = makeEnvironment()
        defer { tearDown(environment) }
        let bytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A])
        write(environment) { $0.setData(bytes, forType: .png) }
        let capture = try XCTUnwrap(ClipboardCapture.read(environment.board, preferences: environment.defaults))
        XCTAssertEqual(capture.kind, .image)
        XCTAssertEqual(capture.items.first?[NSPasteboard.PasteboardType.png.rawValue], bytes)
    }

    // MARK: - 机密类型过滤

    func testRejectsOnePasswordConcealedType() {
        let environment = makeEnvironment()
        defer { tearDown(environment) }
        write(environment) {
            $0.setString("correct horse battery staple", forType: .string)
            $0.setString("1", forType: .init("com.agilebits.onepassword"))
        }
        XCTAssertNil(ClipboardCapture.read(environment.board, preferences: environment.defaults))
    }

    func testRejectsAutoGeneratedPasteboardType() {
        let environment = makeEnvironment()
        defer { tearDown(environment) }
        write(environment) {
            $0.setString("generated", forType: .string)
            $0.setString("1", forType: .init("org.nspasteboard.AutoGeneratedType"))
        }
        XCTAssertNil(ClipboardCapture.read(environment.board, preferences: environment.defaults))
    }

    func testConcealedTypeListCoversPasswordManagersAndTransientMarkers() {
        let expected: Set<String> = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
                                     "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword",
                                     "Pasteboard generator type", "com.typeit4me.clipping",
                                     "de.petermaurer.TransientPasteboardType", "net.antelle.keeweb"]
        XCTAssertTrue(ClipboardCapture.concealedTypes.isSuperset(of: expected))
    }

    func testRejectsEveryWritableBuiltInConcealedType() {
        let concealed = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
                         "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword",
                         "com.typeit4me.clipping", "de.petermaurer.TransientPasteboardType",
                         "net.antelle.keeweb"]
        for type in concealed {
            let environment = makeEnvironment()
            defer { tearDown(environment) }
            write(environment) {
                $0.setString("secret", forType: .string)
                $0.setString("1", forType: .init(type))
            }
            XCTAssertNil(ClipboardCapture.read(environment.board, preferences: environment.defaults), "未过滤机密类型 \(type)")
        }
    }

    func testRejectsUserConfiguredExtraType() {
        let environment = makeEnvironment()
        defer { tearDown(environment) }
        environment.defaults.set(["com.example.internal-secret"], forKey: "ignoredPasteboardTypes")
        write(environment) {
            $0.setString("secret", forType: .string)
            $0.setString("1", forType: .init("com.example.internal-secret"))
        }
        XCTAssertNil(ClipboardCapture.read(environment.board, preferences: environment.defaults))
    }

    func testUnknownExtraTypeDoesNotBlockCapture() throws {
        let environment = makeEnvironment()
        defer { tearDown(environment) }
        write(environment) {
            $0.setString("normal text", forType: .string)
            $0.setString("1", forType: .init("com.example.benign"))
        }
        XCTAssertNotNil(ClipboardCapture.read(environment.board, preferences: environment.defaults))
    }

    // MARK: - 正则排除

    func testRejectsTextMatchingIgnoreRegexp() {
        let environment = makeEnvironment()
        defer { tearDown(environment) }
        environment.defaults.set(["^\\d{6}$"], forKey: "ignoreRegexp")
        write(environment) { $0.setString("123456", forType: .string) }
        XCTAssertNil(ClipboardCapture.read(environment.board, preferences: environment.defaults))
    }

    func testKeepsTextWhenRegexpDoesNotMatch() throws {
        let environment = makeEnvironment()
        defer { tearDown(environment) }
        environment.defaults.set(["^\\d{6}$"], forKey: "ignoreRegexp")
        write(environment) { $0.setString("1234567", forType: .string) }
        XCTAssertNotNil(ClipboardCapture.read(environment.board, preferences: environment.defaults))
    }

    func testInvalidRegexpIsIgnoredInsteadOfDroppingCapture() throws {
        let environment = makeEnvironment()
        defer { tearDown(environment) }
        environment.defaults.set(["([unclosed"], forKey: "ignoreRegexp")
        write(environment) { $0.setString("text", forType: .string) }
        XCTAssertNotNil(ClipboardCapture.read(environment.board, preferences: environment.defaults))
    }
}
